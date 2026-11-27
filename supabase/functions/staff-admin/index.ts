// إدارة حسابات الموظفين — تُستدعى من لوحة التحكم، ويُسمح بها للمدير فقط.
// المفتاح السري يبقى داخل Supabase ولا يصل للمتصفح أبداً.
import { createClient } from "npm:@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const DOMAIN = "staff.kuwaitikitchen.app";
const ROLES = ["admin", "reception", "kitchen"];
const reply = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

// المفتاح السري توفّره Supabase للدالة تلقائياً (بالاسم القديم أو الجديد)
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? Deno.env.get("SUPABASE_SECRET_KEY") ?? "";

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    if (!SERVICE_KEY) return reply({ error: "NO_SERVICE_KEY" });
    const admin = createClient(Deno.env.get("SUPABASE_URL")!, SERVICE_KEY, {
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const token = (req.headers.get("Authorization") || "").replace(/^Bearer\s+/i, "");
    const { data: who, error: whoErr } = await admin.auth.getUser(token);
    if (whoErr || !who?.user) return reply({ error: "UNAUTHORIZED" });
    const { data: me } = await admin.from("staff").select("role, active").eq("user_id", who.user.id).maybeSingle();
    if (!me || me.role !== "admin" || !me.active) return reply({ error: "FORBIDDEN" });

    const b = await req.json();

    if (b.action === "create") {
      const username = String(b.username || "").trim().toLowerCase();
      const name = String(b.name || "").trim().slice(0, 60);
      const password = String(b.password || "");
      if (!/^[a-z0-9._-]{3,30}$/.test(username)) return reply({ error: "BAD_USERNAME" });
      if (!ROLES.includes(b.role)) return reply({ error: "BAD_ROLE" });
      if (password.length < 6) return reply({ error: "WEAK_PASSWORD" });
      const { data: created, error } = await admin.auth.admin.createUser({
        email: `${username}@${DOMAIN}`, password, email_confirm: true,
      });
      if (error || !created?.user) return reply({ error: /already|exists|registered/i.test(error?.message || "") ? "USERNAME_TAKEN" : (error?.message || "CREATE_FAILED") });
      const { error: insErr } = await admin.from("staff").insert({ user_id: created.user.id, role: b.role, name, username, can_reports: b.role !== "kitchen" && !!b.can_reports });
      if (insErr) { await admin.auth.admin.deleteUser(created.user.id); return reply({ error: insErr.message }); }
      return reply({ ok: true, user_id: created.user.id });
    }

    if (b.action === "password") {
      if (String(b.password || "").length < 6) return reply({ error: "WEAK_PASSWORD" });
      const { error } = await admin.auth.admin.updateUserById(String(b.user_id), { password: String(b.password) });
      return error ? reply({ error: error.message }) : reply({ ok: true });
    }

    if (b.action === "remove") {
      if (b.user_id === who.user.id) return reply({ error: "CANNOT_REMOVE_SELF" });
      const { error } = await admin.auth.admin.deleteUser(String(b.user_id));
      return error ? reply({ error: error.message }) : reply({ ok: true });
    }

    return reply({ error: "BAD_ACTION" });
  } catch (e) {
    return reply({ error: String((e as Error)?.message || e) });
  }
});
