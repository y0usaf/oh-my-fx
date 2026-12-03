
export const SKIP_THOUGHT_STEP = { type: "thought", signature: "skip_thought_signature_validator" };

export function unsignedFunctionCallError(body: any): string | null {
  const input = body?.input;
  if (!Array.isArray(input)) return null;
  let signed = false;
  for (const step of input) {
    if (step?.type === "user_input" || step?.type === "function_result") {
      signed = false;
    } else if (step?.type === "thought") {
      if (typeof step.signature === "string" && step.signature.length > 0) signed = true;
    } else if (step?.type === "function_call" && !signed) {
      return `Function call is missing a thought_signature in functionCall parts (name=${step.name}).`;
    }
  }
  return null;
}

export function unsignedFunctionCallResponse(message: string): Response {
  return Response.json({ error: { code: 400, message, status: "INVALID_ARGUMENT" } }, { status: 400 });
}

export function isPermissionReviewRequest(body: any): boolean {
  return Array.isArray(body?.tools) && body.tools.some((tool: any) => tool?.name === "permission_decision");
}

export function pendingCallSteps(body: any): { before: unknown; call: any } {
  const input: any[] = Array.isArray(body?.input) ? body.input : [];
  let index = -1;
  input.forEach((step, i) => {
    if (step?.type === "function_call") index = i;
  });
  return { before: index > 0 ? input[index - 1] : undefined, call: index >= 0 ? input[index] : undefined };
}

type SseEvent = readonly [name: string, data: string | Record<string, unknown>];

function sse(events: readonly SseEvent[]): Response {
  const text = events
    .map(([name, data]) => `event: ${name}\ndata: ${typeof data === "string" ? data : JSON.stringify(data)}\n\n`)
    .join("");
  return new Response(text, { status: 200, headers: { "content-type": "text/event-stream" } });
}

function created(id: string, model: string): SseEvent {
  return ["interaction.created", {
    event_type: "interaction.created",
    interaction: { id, status: "in_progress", object: "interaction", model },
  }];
}

function finished(id: string, status: "completed" | "requires_action"): SseEvent[] {
  return [
    ["interaction.completed", {
      event_type: "interaction.completed",
      interaction: { id, status, usage: { total_input_tokens: 12, total_output_tokens: 6 } },
    }],
    ["done", "[DONE]"],
  ];
}

export function textReply(model: string, id: string, text: string): Response {
  return sse([
    created(id, model),
    ["step.start", { event_type: "step.start", index: 0, step: { type: "model_output" } }],
    ["step.delta", { event_type: "step.delta", index: 0, delta: { type: "text", text } }],
    ["step.stop", { event_type: "step.stop", index: 0 }],
    ...finished(id, "completed"),
  ]);
}

export function functionCallReply(params: {
  model: string;
  id: string;
  callId: string;
  name: string;
  args: Record<string, unknown>;
  signature?: string;
}): Response {
  const events: SseEvent[] = [created(params.id, params.model)];
  let index = 0;
  if (params.signature) {
    events.push(
      ["step.start", { event_type: "step.start", index, step: { type: "thought" } }],
      ["step.delta", { event_type: "step.delta", index, delta: { type: "thought_signature", signature: params.signature } }],
      ["step.stop", { event_type: "step.stop", index }],
    );
    index += 1;
  }
  events.push(
    ["step.start", {
      event_type: "step.start",
      index,
      step: { type: "function_call", id: params.callId, name: params.name, arguments: params.args },
    }],
    ["step.stop", { event_type: "step.stop", index }],
    ...finished(params.id, "requires_action"),
  );
  return sse(events);
}
