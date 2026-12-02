// NOVA AI — passerelle de vérification (phase 1)
// Vérifie la session, le tarif actif et le solde.
// Aucun débit ni génération n'est effectué dans cette version.
// La clé publishable est publique; aucune clé secrète n'est utilisée ici.

import { createClient } from "npm:@supabase/supabase-js@2";

const allowedOrigin = "https://ketur93emre-hue.github.io";
const corsHeaders = {
  "Access-Control-Allow-Origin": allowedOrigin,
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
  if (origin && origin !== allowedOrigin) {
    return json({ error: "Origine non autorisée." }, 403);
  }

  const authorization = req.headers.get("Authorization");
  const token = authorization?.startsWith("Bearer ")
    ? authorization.slice("Bearer ".length)
    : "";
  if (!token) return json({ error: "Connexion requise." }, 401);

  try {
    const supabaseUrl = Deno.env.get("SUPABASE_URL");
    const keysRaw = Deno.env.get("SUPABASE_PUBLISHABLE_KEYS");
    if (!supabaseUrl || !keysRaw) {
      console.error("Configuration Supabase publishable manquante.");
      return json({ error: "Service temporairement indisponible." }, 503);
    }

    const keys = JSON.parse(keysRaw);
    const publishableKey = keys.default;
    if (typeof publishableKey !== "string" || !publishableKey) {
      return json({ error: "Clé publique Supabase indisponible." }, 503);
    }

    const supabase = createClient(supabaseUrl, publishableKey, {
      global: { headers: { Authorization: authorization! } },
      auth: { persistSession: false, autoRefreshToken: false },
    });

    const { data: userData, error: userError } = await supabase.auth.getUser(token);
    if (userError || !userData.user) {
      return json({ error: "Session invalide. Reconnecte-toi." }, 401);
    }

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
        supabase.from("credit_costs")
          .select("credits")
          .eq("feature", body.feature)
          .eq("variant", body.variant)
          .eq("enabled", true)
          .maybeSingle(),
        supabase.from("credit_wallets")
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
      message: "Vérification réussie. Aucun fournisseur n'est connecté et aucun crédit n'a été débité.",
    });
  } catch (error) {
    console.error("Erreur inattendue dans nova-gateway.", error);
    return json({ error: "Erreur interne. Réessaie plus tard." }, 500);
  }
});
