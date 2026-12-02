// NOVA AI — passerelle serveur sécurisée (phase 1)
// Cette version vérifie l'identité, le tarif activé et le solde.
// Elle NE débite PAS les crédits et NE lance PAS de génération tant qu'aucun fournisseur
// n'a été validé et connecté. Ne jamais placer une clé secrète dans le navigateur.

import { createClient } from "npm:@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "https://ketur93emre-hue.github.io",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Vary": "Origin",
};

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }
  if (req.method !== "POST") {
    return json({ error: "Méthode non autorisée." }, 405);
  }

  const origin = req.headers.get("origin");
  if (origin && origin !== "https://ketur93emre-hue.github.io") {
    return json({ error: "Origine non autorisée." }, 403);
  }

  const authHeader = req.headers.get("Authorization");
  if (!authHeader?.startsWith("Bearer ")) {
    return json({ error: "Connexion requise." }, 401);
  }

  try {
    const supabaseUrl = Deno.env.get("SUPABASE_URL");
    const publishableKeysRaw = Deno.env.get("SUPABASE_PUBLISHABLE_KEYS");
    const secretKeysRaw = Deno.env.get("SUPABASE_SECRET_KEYS");
    if (!supabaseUrl || !publishableKeysRaw || !secretKeysRaw) {
      console.error("Configuration Supabase manquante.");
      return json({ error: "Service temporairement indisponible." }, 503);
    }

    const publishableKeys = JSON.parse(publishableKeysRaw);
    const secretKeys = JSON.parse(secretKeysRaw);
    const publishableKey = publishableKeys.default;
    const secretKey = secretKeys.default;
    if (!publishableKey || !secretKey) {
      console.error("Clés Supabase default manquantes.");
      return json({ error: "Service temporairement indisponible." }, 503);
    }

    const token = authHeader.slice("Bearer ".length);
    const userClient = createClient(supabaseUrl, publishableKey, {
      global: { headers: { Authorization: authHeader } },
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const { data: userData, error: userError } = await userClient.auth.getUser(token);
    if (userError || !userData.user) {
      return json({ error: "Session invalide. Reconnecte-toi." }, 401);
    }

    const admin = createClient(supabaseUrl, secretKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    });

    let body: { feature?: string; variant?: string };
    try {
      body = await req.json();
    } catch {
      return json({ error: "Corps de requête invalide." }, 400);
    }

    const allowedFeatures = new Set(["image", "video", "voice", "music", "assistant"]);
    if (
      typeof body.feature !== "string" ||
      !allowedFeatures.has(body.feature) ||
      typeof body.variant !== "string" ||
      !/^[a-z0-9_]{2,64}$/.test(body.variant)
    ) {
      return json({ error: "Fonctionnalité ou variante invalide." }, 400);
    }

    const [{ data: price, error: priceError }, { data: wallet, error: walletError }] =
      await Promise.all([
        admin.from("credit_costs")
          .select("credits")
          .eq("feature", body.feature)
          .eq("variant", body.variant)
          .eq("enabled", true)
          .maybeSingle(),
        admin.from("credit_wallets")
          .select("balance")
          .eq("user_id", userData.user.id)
          .maybeSingle(),
      ]);

    if (priceError || walletError) {
      console.error("Erreur de lecture tarif/portefeuille.", priceError || walletError);
      return json({ error: "Impossible de vérifier les crédits." }, 503);
    }
    if (!price) {
      return json({ error: "Cette fonctionnalité n'est pas encore disponible." }, 409);
    }
    if (!wallet) {
      return json({ error: "Portefeuille introuvable." }, 404);
    }

    return json({
      authenticated: true,
      feature: body.feature,
      variant: body.variant,
      requiredCredits: price.credits,
      availableCredits: wallet.balance,
      enoughCredits: wallet.balance >= price.credits,
      generationEnabled: false,
      message: "Vérification réussie. Le fournisseur IA n'est pas encore connecté. Aucun crédit n'a été débité.",
    });
  } catch (error) {
    console.error("Erreur inattendue dans nova-gateway.", error);
    return json({ error: "Erreur interne. Réessaie plus tard." }, 500);
  }
});
