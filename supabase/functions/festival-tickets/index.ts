const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Content-Type": "application/json; charset=utf-8",
};

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: cors });

async function sha256(token: string) {
  const bytes = new TextEncoder().encode(token);
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

Deno.serve(async (request) => {
  if (request.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (request.method !== "POST") return json({ error: "method_not_allowed" }, 405);

  const url = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !serviceKey) return json({ error: "server_not_configured" }, 503);

  let body: Record<string, unknown>;
  try {
    const raw = await request.text();
    if (raw.length > 12000) return json({ error: "request_too_large" }, 413);
    body = JSON.parse(raw);
  } catch {
    return json({ error: "invalid_json" }, 400);
  }

  const action = body.action;
  if (action === "catalog") {
    const response = await fetch(`${url}/rest/v1/rpc/ticket_catalog`, {
      method: "POST",
      headers: { apikey: serviceKey, Authorization: `Bearer ${serviceKey}`, "Content-Type": "application/json" },
      body: "{}",
    });
    return json(await response.json(), response.status);
  }

  if (action !== "issue" && action !== "cancel" && action !== "mine" && action !== "show") return json({ error: "unknown_action" }, 400);
  const token = typeof body.ownerToken === "string" ? body.ownerToken : "";
  // Browser-generated 256-bit token. Never log or return it from the function.
  if (!/^[a-f0-9]{64}$/i.test(token)) return json({ error: "invalid_owner_token" }, 400);
  const ownerHash = await sha256(token.toLowerCase());

  let rpc: string;
  let args: Record<string, unknown>;
  if (action === "mine") {
    rpc = "my_tickets";
    args = { p_owner_hash: ownerHash };
  } else if (action === "show") {
    if (typeof body.ticketId !== "string") return json({ error: "invalid_ticket_request" }, 400);
    rpc = "ticket_detail";
    args = { p_ticket_id: body.ticketId, p_owner_hash: ownerHash };
  } else if (action === "issue") {
    if (typeof body.sessionId !== "string" || typeof body.idempotencyKey !== "string" || !Number.isInteger(body.attendeeCount) || Number(body.attendeeCount) < 1 || Number(body.attendeeCount) > 4 || body.allAttendeesConfirmed !== true) return json({ error: "invalid_issue_request" }, 400);
    rpc = "issue_ticket";
    args = { p_session_id: body.sessionId, p_owner_hash: ownerHash, p_idempotency_key: body.idempotencyKey, p_attendee_count: body.attendeeCount, p_all_attendees_confirmed: body.allAttendeesConfirmed };
  } else {
    if (typeof body.ticketId !== "string") return json({ error: "invalid_cancel_request" }, 400);
    rpc = "cancel_ticket";
    args = { p_ticket_id: body.ticketId, p_owner_hash: ownerHash };
  }

  const response = await fetch(`${url}/rest/v1/rpc/${rpc}`, {
    method: "POST",
    headers: { apikey: serviceKey, Authorization: `Bearer ${serviceKey}`, "Content-Type": "application/json" },
    body: JSON.stringify(args),
  });
  const result = await response.json().catch(() => ({ error: "invalid_server_response" }));
  if (!response.ok) {
    const message = typeof result.message === "string" ? result.message : "ticket_request_failed";
    const databaseCode = typeof result.code === "string" ? result.code : "";
    if (databaseCode === "55P03" || databaseCode === "57014") {
      return json({ error: "queue_timeout", code: databaseCode }, 503);
    }
    const status = message.includes("not_found") ? 404 : message.includes("closed") || message.includes("outside") || message.includes("period") || message.includes("current") || message.includes("full") || message.includes("overlapping") ? 409 : 400;
    const safeMessage = message.replace(/^.*?:\s*/, "").replace(/[\r\n].*$/s, "");
    return json({ error: safeMessage, code: safeMessage }, status);
  }
  return json(result);
});
