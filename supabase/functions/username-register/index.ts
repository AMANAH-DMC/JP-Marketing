import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const json = (body: Record<string, unknown>, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method not allowed" }, 405);

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
  if (!supabaseUrl || !serviceRoleKey || !anonKey) {
    return json({ error: "Username enrollment is not configured." }, 503);
  }

  try {
    const body = await req.json();
    const username = String(body?.username ?? "").trim().toLowerCase();
    const password = typeof body?.password === "string" ? body.password : "";

    if (!/^[a-z0-9][a-z0-9._-]{2,39}$/.test(username)) {
      return json({ error: "Username must be 3–40 characters using letters, numbers, dots, underscores, or hyphens." }, 400);
    }
    if (password.length < 12 || password.length > 128) {
      return json({ error: "Password must be between 12 and 128 characters." }, 400);
    }

    const adminClient = createClient(supabaseUrl, serviceRoleKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const authClient = createClient(supabaseUrl, anonKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    });

    const { data: existing, error: lookupError } = await adminClient
      .from("member_login_usernames")
      .select("user_id")
      .eq("username", username)
      .maybeSingle();
    if (lookupError) {
      console.error("Username availability check failed:", lookupError.message);
      return json({ error: "Username availability could not be checked." }, 500);
    }
    if (existing) return json({ error: "That username is already taken. Choose another username." }, 409);

    // Supabase Auth requires an email-shaped identity. This generated .invalid
    // address is not a real mailbox, is never shown to the member, and cannot
    // receive mail. Members enroll and sign in only with their username.
    const internalEmail = `jp-${crypto.randomUUID()}@accounts.jpmarketing.invalid`;
    const { data: created, error: createError } = await adminClient.auth.admin.createUser({
      email: internalEmail,
      password,
      email_confirm: true,
      user_metadata: { login_username: username },
    });
    if (createError || !created.user) {
      console.error("Internal Auth account creation failed:", createError?.message ?? "No user returned");
      return json({ error: "The account could not be created. Please try again or contact an administrator." }, 400);
    }

    const { error: mappingError } = await adminClient
      .from("member_login_usernames")
      .insert({ user_id: created.user.id, username });
    if (mappingError) {
      await adminClient.auth.admin.deleteUser(created.user.id);
      if (mappingError.code === "23505") {
        return json({ error: "That username is already taken. Choose another username." }, 409);
      }
      console.error("Username mapping creation failed:", mappingError.message);
      return json({ error: "The username could not be assigned. Please try again." }, 500);
    }

    const { data: signIn, error: signInError } = await authClient.auth.signInWithPassword({
      email: internalEmail,
      password,
    });
    if (signInError || !signIn.session) {
      console.error("New account session creation failed:", signInError?.message ?? "No session returned");
      await adminClient.auth.admin.deleteUser(created.user.id);
      return json({ error: "The account session could not be started. Please try again." }, 500);
    }

    return json({
      session: {
        access_token: signIn.session.access_token,
        refresh_token: signIn.session.refresh_token,
      },
    });
  } catch (error) {
    console.error("Username enrollment failed:", error instanceof Error ? error.message : "Unknown error");
    return json({ error: "Username enrollment could not be completed. Please try again." }, 400);
  }
});
