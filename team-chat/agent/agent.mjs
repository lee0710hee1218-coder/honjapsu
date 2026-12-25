import fs from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { UserError, draft, loadData, printFile, writeFiles } from "./lib.mjs";

const here = path.dirname(fileURLToPath(import.meta.url));

const log = (...a) => console.log(new Date().toLocaleString("ko-KR"), ...a);
const must = ({ data, error }) => {
  if (error) throw new Error(error.message);
  return data;
};

export function createAgent({ supabase, claude, dataDir = path.join(here, "data"), workDir = path.join(here, "work"), print = printFile }) {
  const finish = async (id, status, extra = {}) =>
    must(await supabase.rpc("chat_agent_finish", { p_id: id, p_status: status, ...extra }));

  async function makeDraft(task) {
    const [members, recent, tasks] = await Promise.all([
      supabase.from("chat_members").select("*"),
      supabase.from("chat_messages").select("*").eq("room", task.room).order("id", { ascending: false }).limit(30),
      supabase.from("chat_tasks").select("*").eq("room", task.room).order("id", { ascending: false }).limit(20),
    ]).then((all) => all.map(must));
    const nameOf = (id) => members.find((m) => m.user_id === id)?.name ?? "알 수 없음";
    const history = recent
      .filter((m) => m.id < task.message_id)
      .reverse()
      .map((m) => `${nameOf(m.user_id)}: ${m.body}`)
      .join("\n");

    const previous = [];
    for (const t of tasks) {
      if (t.id >= task.id || !t.files.length || previous.length === 3) continue;
      const saved = await fs.readFile(path.join(workDir, String(t.id), "draft.json"), "utf8").catch(() => null);
      if (saved) previous.unshift(saved);
    }

    const { result, usage } = await draft(claude, {
      data: await loadData(dataDir),
      history,
      previous: previous.join("\n\n"),
      request: task.body,
      requester: nameOf(task.requester),
    });
    log(`작업 ${task.id}: 토큰 입력 ${usage.input_tokens}, 캐시 ${usage.cache_read_input_tokens ?? 0}, 출력 ${usage.output_tokens}`);

    const dir = path.join(workDir, String(task.id));
    const made = await writeFiles(result.files, dir);
    await fs.writeFile(path.join(dir, "draft.json"), JSON.stringify(result.files));

    const files = [];
    for (const [i, f] of made.entries()) {
      // 저장소 경로에는 한글을 쓸 수 없어 번호로 저장하고, 실제 이름은 목록에 기록합니다.
      const key = `${task.id}/${Date.now()}-${i + 1}${path.extname(f.name)}`;
      const contentType = f.printable
        ? "application/pdf"
        : "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet";
      must(await supabase.storage.from("chat-files").upload(key, await fs.readFile(f.file), { contentType }));
      files.push({ name: f.name, kind: f.kind, printable: f.printable, path: key });
    }
    await finish(task.id, files.some((f) => f.printable) ? "review" : "done", { p_reply: result.reply, p_files: files });
  }

  async function printTask(task) {
    let printed = 0;
    try {
      for (const f of task.files.filter((f) => f.printable)) {
        await print(path.join(workDir, String(task.id), path.basename(f.name)), f.kind);
        printed++;
      }
    } catch (e) {
      log(`작업 ${task.id} 출력 오류:`, e.message);
      const why = e instanceof UserError ? e.message : "프린터 오류입니다. 프린터 상태를 확인해 주세요.";
      const done = printed ? ` 앞의 ${printed}개는 이미 프린터로 보냈습니다.` : "";
      await finish(task.id, "review", { p_note: why + done });
      return;
    }
    await finish(task.id, "done", { p_note: `${printed}개 문서를 프린터로 보냈습니다.` });
  }

  /** 대기 중인 작업을 모두 처리 */
  let busy = false;
  let again = false;
  let interrupted = true; // 시작 직후나 연결 오류 뒤에는 중간에 멈춘 작업부터 정리
  async function drain() {
    if (busy) {
      again = true;
      return;
    }
    busy = true;
    try {
      if (interrupted) must(await supabase.rpc("chat_agent_recover"));
      interrupted = false;
      do {
        again = false;
        for (let task; (task = must(await supabase.rpc("chat_agent_claim"))[0]); ) {
          log(`작업 ${task.id} 시작 (${task.status})`);
          if (task.status === "printing") {
            await printTask(task);
            continue;
          }
          try {
            await makeDraft(task);
          } catch (e) {
            log(`작업 ${task.id} 오류:`, e);
            await finish(task.id, "failed", {
              p_note: e instanceof UserError ? e.message : "AI 작업 중 오류가 났습니다. 잠시 후 다시 시도해 주세요.",
            });
          }
        }
      } while (again);
    } catch (e) {
      interrupted = true;
      throw e;
    } finally {
      busy = false;
    }
  }

  return { drain };
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const [{ createClient }, { default: Anthropic }] = await Promise.all([
    import("@supabase/supabase-js"),
    import("@anthropic-ai/sdk"),
  ]);
  const { SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY } = await import("../../config.js");
  const supabase = createClient(SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY, { auth: { persistSession: false } });
  must(await supabase.auth.signInWithPassword({ email: process.env.AI_EMAIL, password: process.env.AI_PASSWORD }));

  const agent = createAgent({ supabase, claude: new Anthropic() });
  const wake = () => agent.drain().catch((e) => log("연결 오류:", e.message));
  const ping = async () => {
    const { error } = await supabase.rpc("chat_agent_ping");
    if (error) log("연결 오류:", error.message);
  };
  // 새 작업이 등록되는 순간 깨어나고, 연결이 끊겼을 때를 대비해 15초마다 한 번 더 봅니다. (AI 비용 없음)
  supabase
    .channel("agent")
    .on("postgres_changes", { event: "*", schema: "public", table: "chat_tasks" }, wake)
    .subscribe(wake);
  setInterval(wake, 15_000);
  setInterval(ping, 30_000);
  ping();
  log("AI 직원이 대기 중입니다. 이 창을 닫으면 멈춥니다.");
}
