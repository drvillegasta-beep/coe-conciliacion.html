// COE Conciliación · Lector de comprobantes (antes vivía en el bot de Railway: /leer-comprobante)
// Lo llama _con_leer() desde la base con la llave x-coe-key (con_config.webhook_key).
// Requiere el secreto ANTHROPIC_API_KEY en Supabase (Edge Functions → Secrets).
import { createClient } from 'npm:@supabase/supabase-js@2.49.4';
const sb = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
const json = (o: unknown, s = 200) => new Response(JSON.stringify(o), { status: s, headers: { 'Content-Type': 'application/json' } });
let LLAVE: string | null = null, LLAVE_EN = 0;

const INSTRUCCIONES_LECTURA = {
  auto: `Identifica qué documento de caja es y extrae sus datos. Es de una clínica en México.
Tipos posibles:
- "eoptics": "Hoja de Corte" o "Resumen del corte" del sistema eOptics. Tiene "Corte Consecutivo", "Sucursal", "Cajero",
  "Totales X Tipo de Pago" y lista de ventas o pacientes. Extrae efectivo, tarjeta (débito + crédito) y transferencia
  de los totales por tipo de pago (si solo dice Total $0.00, todo es 0). Extrae también el número de "Corte Consecutivo",
  el texto de "Sucursal", si el título dice "PARCIAL" y el rango de fecha y hora del corte.
  No uses "Efectivo Ventas" ni los datos del reciclador (Efe Ini/Fin Reciclador o Cassette).
- "depositador": comprobante de UN depósito de efectivo. En esta clínica suele ser un "Recibo de pago" de "CENTRO OCULAR TACAMBARO"
  con FECHA, SUCURSAL, PEDIDO, IMPORTE, TOTAL PAGADO y "FORMA PAGO: EF" (a veces con "Total cobrado" y "Totales X Tipo de Pago" abajo),
  o un ticket de la máquina depositadora o recicladora. Usa TOTAL PAGADO (o el monto depositado) como total y la hora de FECHA.
- "corte_dia": corte FINAL DEL DÍA de la máquina recicladora/depositadora. En esta clínica es un ticket "Resumen del corte del <fecha>"
  con "Efe Ini Reciclador", "Efe Ini Cassette", "Efectivo Ventas", "Efe Fin Reciclador" y "Total", o un "Detalle del corte"
  con "AperturaRec", la lista de ventas en efectivo, "CierreRec" y "Total ventas día". Si NO tiene "Totales X Tipo de Pago" ni
  "Corte Consecutivo", no es eOptics: es corte_dia. Usa como total "Efectivo Ventas" (o "Total ventas día", o "Total").
- "voucher": cierre de lote de una terminal bancaria. Extrae el total neto del lote y el número de lote.
- "transferencia": comprobante o captura de una transferencia bancaria o SPEI recibida (también un CEP de Banxico o un pago en tienda a cuenta o tarjeta).
  Extrae monto, fecha y hora de la operación (o del abono), la "clave de rastreo" (o folio de operación único) en "rastreo" y la
  "referencia" numérica. Si el banco imprime el mismo número fijo en todos sus comprobantes, ese número no es la clave de rastreo.
- "otro": cualquier otra cosa. Si es "otro", agrega "descripcion" con lo que ves en pocas palabras.
Responde según el tipo, por ejemplo:
{"tipo":"eoptics","legible":true,"fecha":"YYYY-MM-DD","efectivo":0,"tarjeta":0,"transferencia":0,"consecutivo":"2753","sucursal":"texto","parcial":true,"desde":"HH:MM o null","hasta":"HH:MM o null"}
{"tipo":"depositador","legible":true,"fecha":"YYYY-MM-DD","hora":"HH:MM","total":0}
{"tipo":"corte_dia","legible":true,"fecha":"YYYY-MM-DD","total":0}
{"tipo":"voucher","legible":true,"fecha":"YYYY-MM-DD","lote":"texto o null","total":0}
{"tipo":"transferencia","legible":true,"fecha":"YYYY-MM-DD","hora":"HH:MM o null","rastreo":"texto o null","referencia":"texto o null","monto":0}
{"tipo":"otro","legible":true,"descripcion":"texto corto"}`,
  corte_dia: `Es el corte final del día de la máquina recicladora/depositadora de efectivo de una clínica en México.
Formatos habituales:
- "Resumen del corte del <fecha>" con "Efe Ini Reciclador", "Efe Ini Cassette", "Efectivo Ventas", "Efe Fin Reciclador", "Efe Fin Cassette" y "Total".
- "Detalle del corte" con "AperturaRec", una lista de ventas en efectivo, "CierreRec" y "Total ventas día".
- Cualquier otro corte o cierre del día de la depositadora que sume los depósitos.
El total es "Efectivo Ventas" (o "Total ventas día", o el "Total" del corte). NO uses "Efe Ini" ni "Efe Fin" (son saldos de la máquina).
Si la foto trae también otras hojas (como un corte de eOptics), usa solo la del depositador.
La fecha es la del corte ("Resumen del corte del 24 oct. 2026" → 2026-10-24).
Si no puedes leer el total, responde {"tipo":"corte_dia","legible":false,"total":null,"descripcion":"qué ves"}.
Responde: {"tipo":"corte_dia","legible":true,"fecha":"YYYY-MM-DD o null","total":0}`,
  eoptics: `Es el "Resumen del corte" de caja del sistema eOptics de una clínica en México.
Busca la sección "Totales X Tipo de Pago" (o similar) y extrae el total de cada forma de pago.
- efectivo: total en efectivo.
- tarjeta: suma de tarjeta de débito y crédito (0 si no aparece).
- transferencia: suma de transferencias, interbancarias o SPEI (0 si no aparece).
No uses "Efectivo Ventas" ni los datos del reciclador (Efe Ini/Fin Reciclador o Cassette).
Responde: {"legible":true,"fecha":"YYYY-MM-DD o null","efectivo":0,"tarjeta":0,"transferencia":0}`,
  depositador: `Es el ticket de un depositador o reciclador de efectivo.
Extrae el monto total depositado en esta operación.
Responde: {"legible":true,"fecha":"YYYY-MM-DD o null","hora":"HH:MM o null","total":0}`,
  voucher: `Es el voucher de cierre de lote de una terminal bancaria.
Extrae el total de ventas del lote (si hay devoluciones o cancelaciones, el total neto).
Responde: {"legible":true,"fecha":"YYYY-MM-DD o null","total":0}`,
  transferencia: `Es el comprobante o captura de una transferencia bancaria recibida (SPEI, CEP de Banxico, captura de app bancaria o pago en tienda).
Extrae el monto, la fecha y la hora de la operación (o del abono), la "clave de rastreo" o folio único de la operación en "rastreo"
y la "referencia" numérica. Si el banco imprime el mismo número fijo en todos sus comprobantes, ese número no es la clave de rastreo.
Responde: {"legible":true,"fecha":"YYYY-MM-DD o null","hora":"HH:MM o null","rastreo":"texto o null","referencia":"texto o null","monto":0}`,
};

const b64 = (buf: ArrayBuffer) => { const u = new Uint8Array(buf); let s = ''; for (let i = 0; i < u.length; i += 0x8000) s += String.fromCharCode(...u.subarray(i, i + 0x8000)); return btoa(s); };

Deno.serve(async (req: Request) => {
  if (req.method !== 'POST') return json({ ok: true, servicio: 'con-lector', llave: !!Deno.env.get('ANTHROPIC_API_KEY') });
  if (!new URL(req.url).pathname.endsWith('/leer-comprobante')) return json({ ok: true, ignorado: true });
  if (!LLAVE || Date.now() - LLAVE_EN > 300000) {
    const { data } = await sb.from('con_config').select('valor').eq('clave', 'webhook_key').maybeSingle();
    LLAVE = data?.valor || null; LLAVE_EN = Date.now();
  }
  if (!LLAVE || req.headers.get('x-coe-key') !== LLAVE) return json({ ok: false, error: 'No autorizado' }, 401);
  const api = Deno.env.get('ANTHROPIC_API_KEY');
  if (!api) return json({ ok: false, error: 'Falta la llave del lector (ANTHROPIC_API_KEY) en Supabase.' });
  const { tipo, url, ruta } = await req.json().catch(() => ({}));
  const instr = (INSTRUCCIONES_LECTURA as Record<string, string>)[tipo];
  if (!instr || (!url && !ruta)) return json({ ok: false, error: 'Faltan tipo o archivo' }, 400);
  if (url && !/^https:\/\/ckjkdenwqicdjvodflba\.supabase\.co\//.test(String(url))) return json({ ok: false, error: 'Archivo no permitido' }, 400);
  try {
    let buf: ArrayBuffer, mime: string;
    if (ruta) {
      // Relectura desde la base: el archivo se toma directo del bucket de evidencias
      const { data, error } = await sb.storage.from('con-evidencias').download(String(ruta));
      if (error || !data) throw new Error('No se pudo descargar el archivo');
      buf = await data.arrayBuffer(); mime = data.type || (String(ruta).endsWith('.pdf') ? 'application/pdf' : 'image/jpeg');
    } else {
      const ar = await fetch(url, { signal: AbortSignal.timeout(20000) });
      if (!ar.ok) throw new Error('No se pudo descargar el archivo (' + ar.status + ')');
      buf = await ar.arrayBuffer(); mime = String(ar.headers.get('content-type') || '').split(';')[0];
    }
    if (buf.byteLength > 15e6) throw new Error('Archivo demasiado grande');
    const datos = b64(buf);
    const bloque = mime === 'application/pdf'
      ? { type: 'document', source: { type: 'base64', media_type: 'application/pdf', data: datos } }
      : { type: 'image', source: { type: 'base64', media_type: ['image/png', 'image/webp', 'image/gif'].includes(mime) ? mime : 'image/jpeg', data: datos } };
    const pedir = (modelo: string) => fetch('https://api.anthropic.com/v1/messages', {
      method: 'POST', signal: AbortSignal.timeout(50000),
      headers: { 'x-api-key': api, 'anthropic-version': '2023-06-01', 'content-type': 'application/json' },
      body: JSON.stringify({ model: modelo, max_tokens: 600,
        system: 'Lees comprobantes de caja. Responde SOLO con un objeto JSON válido, sin texto adicional ni comillas de código. ' +
                'Los montos son números sin signo de pesos ni comas. Si la imagen no se puede leer con seguridad, ' +
                'responde {"legible":false,"motivo":"explicación corta en español"}. ' +
                'Las fechas de estos documentos están en formato mexicano DÍA/MES/AÑO: 01/12/2026 es el 1 de diciembre de 2026 ' +
                '(responde "2026-12-01"), nunca el 12 de enero.',
        messages: [{ role: 'user', content: [bloque, { type: 'text', text: instr }] }] }) });
    let r = await pedir(Deno.env.get('CAJA_MODELO') || 'claude-sonnet-5-5');
    if (r.status === 404) r = await pedir('claude-sonnet-4-20250514');
    const j = await r.json();
    if (!r.ok) throw new Error(j?.error?.message || ('Error ' + r.status));
    const texto = (j.content || []).filter((b: any) => b.type === 'text').map((b: any) => b.text).join('').trim()
      .replace(/^```(json)?/i, '').replace(/```$/, '').trim();
    const lectura = JSON.parse(texto);
    for (const k of ['efectivo', 'tarjeta', 'transferencia', 'total', 'monto']) {
      if (k in lectura) lectura[k] = Math.round(Number(String(lectura[k]).replace(/[^0-9.\-]/g, '')) * 100) / 100 || 0;
    }
    return json({ ok: lectura.legible !== false, lectura, error: lectura.legible === false ? (lectura.motivo || 'No se pudo leer') : undefined });
  } catch (e: any) {
    return json({ ok: false, error: 'No se pudo leer el comprobante: ' + String(e?.message || e) });
  }
});
