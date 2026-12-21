// COE Conciliación · Avisos por Telegram (mientras se activa WhatsApp)
// Lo llama _con_telegram(texto) desde la base con x-coe-key (con_config.webhook_key).
// Requiere el secreto TELEGRAM_TOKEN (del bot creado con @BotFather).
// Los chats destino se guardan en con_config.telegram_chats. Si está vacío, se descubren solos:
// basta con agregar el bot a un grupo (o escribirle /start) y mandar {"descubrir": true}.
import { createClient } from 'npm:@supabase/supabase-js@2.49.4';
const sb = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
const json = (o: unknown, s = 200) => new Response(JSON.stringify(o), { status: s, headers: { 'Content-Type': 'application/json' } });

async function cfg(clave: string) {
  const { data } = await sb.from('con_config').select('valor').eq('clave', clave).maybeSingle();
  return data?.valor || '';
}

async function descubrir(token: string) {
  const r = await fetch(`https://api.telegram.org/bot${token}/getUpdates`);
  const j = await r.json();
  if (!j.ok) throw new Error(j.description || 'getUpdates falló');
  const chats = new Map<string, string>();
  for (const u of j.result || []) {
    const c = u.message?.chat || u.my_chat_member?.chat;
    if (c?.id) chats.set(String(c.id), c.title || [c.first_name, c.last_name].filter(Boolean).join(' ') || c.username || String(c.id));
  }
  return chats;
}

Deno.serve(async (req: Request) => {
  if (req.method !== 'POST') return json({ ok: true, servicio: 'con-telegram', token: !!Deno.env.get('TELEGRAM_TOKEN') });
  const llave = await cfg('webhook_key');
  if (!llave || req.headers.get('x-coe-key') !== llave) return json({ ok: false, error: 'No autorizado' }, 401);
  const token = Deno.env.get('TELEGRAM_TOKEN');
  if (!token) return json({ ok: false, error: 'Falta TELEGRAM_TOKEN en Supabase.' });
  const body = await req.json().catch(() => ({}));

  let chats = (await cfg('telegram_chats')).split(',').map(s => s.trim()).filter(Boolean);
  if (body.descubrir || !chats.length) {
    try {
      const encontrados = await descubrir(token);
      if (encontrados.size) {
        const todos = [...new Set([...chats, ...encontrados.keys()])];
        await sb.from('con_config').upsert({ clave: 'telegram_chats', valor: todos.join(',') });
        chats = todos;
      }
      if (body.descubrir) {
        const me = await (await fetch(`https://api.telegram.org/bot${token}/getMe`)).json().catch(() => ({}));
        const wh = await (await fetch(`https://api.telegram.org/bot${token}/getWebhookInfo`)).json().catch(() => ({}));
        return json({ ok: true, bot: me?.result?.username, webhook: wh?.result?.url || '', pendientes: wh?.result?.pending_update_count,
                      chats: Object.fromEntries(encontrados), guardados: chats });
      }
    } catch (e: any) { return json({ ok: false, error: String(e?.message || e) }); }
  }
  if (!chats.length) return json({ ok: false, error: 'Sin chats: agregue el bot al grupo y escriba /start.' });

  const texto = String(body.texto || '').slice(0, 3900);
  if (!texto) return json({ ok: false, error: 'Falta texto' }, 400);
  const boton = body.boton?.url && /^https:\/\//.test(body.boton.url) ? body.boton : null;
  const res: Record<string, unknown> = {};
  for (const chat of chats) {
    const r = await fetch(`https://api.telegram.org/bot${token}/sendMessage`, {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ chat_id: chat, text: texto, disable_web_page_preview: true, ...(body.html ? { parse_mode: 'HTML' } : {}),
        ...(boton ? { reply_markup: { inline_keyboard: [[{ text: boton.texto || 'Abrir en Caja COE', url: boton.url }]] } } : {}) }) });
    const j = await r.json().catch(() => ({}));
    res[chat] = j.ok ? 'ok' : (j.description || r.status);
  }
  return json({ ok: true, enviados: res });
});
