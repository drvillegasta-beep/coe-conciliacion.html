// COE Conciliación · Entrar con Face ID (llaves de acceso / passkeys, WebAuthn)
// reg-opciones / reg-verificar: con la sesión abierta (contraseña), registra la llave de ESTE teléfono.
// auth-opciones / auth-verificar: sin contraseña; Face ID → abre una sesión del usuario dueño de la llave.
import { createClient } from 'npm:@supabase/supabase-js@2.49.4';
import {
  generateRegistrationOptions, verifyRegistrationResponse,
  generateAuthenticationOptions, verifyAuthenticationResponse,
} from 'npm:@simplewebauthn/server@13.1.1';
import { isoBase64URL } from 'npm:@simplewebauthn/server@13.1.1/helpers';

const sb = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
// Origen permitido → dominio de la llave
const ORIGENES: Record<string, string> = {
  'https://drvillegasta-beep.github.io': 'drvillegasta-beep.github.io',
};
const extra = (Deno.env.get('PASSKEY_ORIGEN_PRUEBA') || '').trim(); // p.ej. http://localhost:8765 solo para pruebas
if (extra) ORIGENES[extra] = new URL(extra).hostname;

function cors(origin: string | null) {
  return {
    'Access-Control-Allow-Origin': origin && ORIGENES[origin] ? origin : 'https://drvillegasta-beep.github.io',
    'Access-Control-Allow-Headers': 'content-type, apikey, authorization, x-client-info',
    'Access-Control-Allow-Methods': 'POST, OPTIONS',
    'Vary': 'Origin',
  };
}

async function usuarioDeSesion(token: string) {
  if (!token) return null;
  const { data } = await sb.from('con_sesiones').select('usuario_id, expira, con_usuarios(id, nombre, usuario, rol, activo)')
    .eq('token', token).gt('expira', new Date().toISOString()).maybeSingle();
  const u = (data as any)?.con_usuarios;
  return u && u.activo ? u : null;
}

Deno.serve(async (req: Request) => {
  const origin = req.headers.get('origin');
  const h = { ...cors(origin), 'Content-Type': 'application/json' };
  const json = (o: unknown, s = 200) => new Response(JSON.stringify(o), { status: s, headers: h });
  if (req.method === 'OPTIONS') return new Response('ok', { headers: h });
  if (req.method !== 'POST') return json({ ok: true, servicio: 'con-passkey' });
  if (!origin || !ORIGENES[origin]) return json({ ok: false, error: 'Origen no permitido.' }, 403);
  const rpID = ORIGENES[origin];
  const b = await req.json().catch(() => ({}));

  try {
    if (b.accion === 'reg-opciones') {
      const u = await usuarioDeSesion(b.token);
      if (!u) return json({ ok: false, error: 'Tu sesión terminó. Vuelve a entrar con tu contraseña.' }, 401);
      const { data: ya } = await sb.from('con_passkeys').select('id, transports').eq('usuario_id', u.id);
      const opciones = await generateRegistrationOptions({
        rpName: 'Caja COE', rpID, userName: u.usuario, userDisplayName: u.nombre,
        userID: new TextEncoder().encode(u.id), attestationType: 'none',
        excludeCredentials: (ya || []).map((c: any) => ({ id: c.id, transports: c.transports || undefined })),
        authenticatorSelection: { residentKey: 'required', userVerification: 'required' },
      });
      const { data: r } = await sb.from('con_pk_retos').insert({ reto: opciones.challenge, usuario_id: u.id, tipo: 'reg' }).select('id').single();
      return json({ ok: true, opciones, reto_id: r!.id });
    }

    if (b.accion === 'reg-verificar') {
      const u = await usuarioDeSesion(b.token);
      if (!u) return json({ ok: false, error: 'Tu sesión terminó. Vuelve a entrar con tu contraseña.' }, 401);
      const { data: reto } = await sb.from('con_pk_retos').select('*').eq('id', b.reto_id).eq('tipo', 'reg')
        .eq('usuario_id', u.id).gt('expira', new Date().toISOString()).maybeSingle();
      if (!reto) return json({ ok: false, error: 'El registro tardó demasiado. Intenta de nuevo.' });
      await sb.from('con_pk_retos').delete().eq('id', reto.id);
      const v = await verifyRegistrationResponse({
        response: b.respuesta, expectedChallenge: reto.reto, expectedOrigin: origin, expectedRPID: rpID, requireUserVerification: true,
      });
      if (!v.verified || !v.registrationInfo) return json({ ok: false, error: 'No se pudo verificar Face ID.' });
      const c = v.registrationInfo.credential;
      await sb.from('con_passkeys').upsert({
        id: c.id, usuario_id: u.id, public_key: isoBase64URL.fromBuffer(c.publicKey), counter: c.counter,
        transports: c.transports || null, rp_id: rpID, dispositivo: String(b.dispositivo || '').slice(0, 120),
      });
      await sb.rpc('_con_log', { p_uid: u.id, p_accion: 'passkey_registrada', p_detalle: { rp: rpID } }).then(() => {}, () => {});
      return json({ ok: true });
    }

    if (b.accion === 'auth-opciones') {
      const opciones = await generateAuthenticationOptions({ rpID, userVerification: 'required' });
      const { data: r } = await sb.from('con_pk_retos').insert({ reto: opciones.challenge, tipo: 'auth' }).select('id').single();
      return json({ ok: true, opciones, reto_id: r!.id });
    }

    if (b.accion === 'auth-verificar') {
      const { data: reto } = await sb.from('con_pk_retos').select('*').eq('id', b.reto_id).eq('tipo', 'auth')
        .gt('expira', new Date().toISOString()).maybeSingle();
      if (!reto) return json({ ok: false, error: 'Tardó demasiado. Toca de nuevo “Entrar con Face ID”.' });
      await sb.from('con_pk_retos').delete().eq('id', reto.id);
      const { data: cred } = await sb.from('con_passkeys').select('*').eq('id', b.respuesta?.id).eq('rp_id', rpID).maybeSingle();
      if (!cred) return json({ ok: false, error: 'Face ID no está activado para este teléfono. Entra con tu contraseña y actívalo.' });
      const v = await verifyAuthenticationResponse({
        response: b.respuesta, expectedChallenge: reto.reto, expectedOrigin: origin, expectedRPID: rpID, requireUserVerification: true,
        credential: { id: cred.id, publicKey: isoBase64URL.toBuffer(cred.public_key), counter: Number(cred.counter), transports: cred.transports || undefined },
      });
      if (!v.verified) return json({ ok: false, error: 'Face ID no coincide.' });
      await sb.from('con_passkeys').update({ counter: v.authenticationInfo.newCounter, usado_en: new Date().toISOString() }).eq('id', cred.id);
      const { data: s, error } = await sb.rpc('_con_sesion_passkey', { p_uid: cred.usuario_id });
      if (error || !s?.ok) return json({ ok: false, error: s?.error || 'No se pudo abrir la sesión.' });
      return json({ ok: true, token: s.token });
    }
    return json({ ok: false, error: 'Acción desconocida.' }, 400);
  } catch (e: any) {
    return json({ ok: false, error: 'Face ID: ' + String(e?.message || e) });
  }
});
