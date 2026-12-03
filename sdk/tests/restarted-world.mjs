import { local } from "../durable/local.mjs";
import { world } from "../durable/world.mjs";

const { createWorld } = await import(new URL("../durable/node_modules/@workflow/world-local/dist/index.js", import.meta.url).href);

const appWorkflow = "app/flow";
const libfxPrefix = "__libfx_wkf_workflow_";

const workflowPrefix = (namespace) => (namespace ? `__${namespace}_wkf_workflow_` : "__wkf_workflow_");

export async function restartedWorldAt(dir, { recover = true, namespace, ...options } = {}) {
  const instance = createWorld({ dataDir: dir, recoverActiveRuns: recover });
  const deliveries = [];
  const failing = new Set();
  const register = instance.registerHandler.bind(instance);
  instance.registerHandler = (prefix, handler) => register(prefix, async (request) => {
    const body = await request.clone().json().catch(() => null);
    const response = await handler(request);
    if (body && typeof body === "object" && body.input === undefined && typeof body.runId === "string") {
      const consumer = prefix === libfxPrefix ? "libfx" : "workflow";
      deliveries.push({
        runId: body.runId,
        consumer,
        queueName: request.headers.get("x-vqs-queue-name"),
        attempt: Number(request.headers.get("x-vqs-message-attempt")),
        status: response.status,
        ...(consumer === "workflow" ? { outcome: failing.delete(body.runId) ? "failed" : "ran" } : {}),
      });
    }
    return response;
  });
  const workflowQueue = workflowPrefix(namespace);
  instance.registerHandler(workflowQueue, instance.createQueueHandler(workflowQueue, async ({ runId }) => {
    const run = await instance.runs.get(runId);
    if (run.workflowName === appWorkflow) return;
    await instance.events.create(runId, {
      eventType: "run_failed",
      ...(instance.specVersion === undefined ? {} : { specVersion: instance.specVersion }),
      eventData: { error: { name: "WorkflowNotRegisteredError", message: `Workflow "${run.workflowName}" is not registered in this deployment` }, errorCode: "RUNTIME_ERROR" },
    });
    failing.add(runId);
  }));
  const { world: _create, owned: _owned, name: _name, ...settings } = local({ dir });
  return {
    instance,
    deliveries,
    durability: world(instance, { name: "app", ...settings, ...options }),
    async start() {
      const previous = process.env.WORKFLOW_QUEUE_NAMESPACE;
      if (namespace === undefined) delete process.env.WORKFLOW_QUEUE_NAMESPACE;
      else process.env.WORKFLOW_QUEUE_NAMESPACE = namespace;
      try {
        await instance.start();
      } finally {
        if (previous === undefined) delete process.env.WORKFLOW_QUEUE_NAMESPACE;
        else process.env.WORKFLOW_QUEUE_NAMESPACE = previous;
      }
    },
    async run(runId) {
      const run = await instance.runs.get(runId);
      return { status: run.status, namespace: run.executionContext?.queueNamespace ?? null };
    },
    close: () => instance.close().catch(() => {}),
  };
}

function ulid(now = Date.now()) {
  const alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";
  let time = "";
  for (let rest = now, index = 0; index < 10; index += 1, rest = Math.floor(rest / 32)) time = alphabet[rest % 32] + time;
  let random = "";
  for (const byte of crypto.getRandomValues(new Uint8Array(16))) random += alphabet[byte % 32];
  return time + random;
}

export async function createAppRun(instance) {
  const spec = instance.specVersion === undefined ? {} : { specVersion: instance.specVersion };
  const runId = `wrun_${typeof instance.createRunId === "function" ? instance.createRunId({}) : ulid()}`;
  const deploymentId = typeof instance.getDeploymentId === "function" ? await instance.getDeploymentId() : "app";
  await instance.events.create(runId, { eventType: "run_created", ...spec, eventData: { deploymentId, workflowName: appWorkflow, input: new TextEncoder().encode("[]") } });
  await instance.events.create(runId, { eventType: "run_started", ...spec });
  return runId;
}
