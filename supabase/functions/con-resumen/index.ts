// COE Conciliación · Resumen mensual de eventualidades con sugerencias
// Lo llama _con_resumen_disparar(mes) (cron del día 1 a las 9:00 o el botón "Generar" del panel) con x-coe-key.
// Calcula los datos del mes (_con_resumen_datos), pide sugerencias a Claude (con respaldo por reglas),
// guarda en con_resumenes y avisa al iPhone de la Dirección (salvo avisar: false).
import { createClient } from 'npm:@supabase/supabase-js@2.49.4';
const sb = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } });
const json = (o: unknown, s = 200) => new Response(JSON.stringify(o), { status: s, headers: { 'Content-Type': 'application/json' } });
const MESES = ['enero','febrero','marzo','abril','mayo','junio','julio','agosto','septiembre','octubre','noviembre','diciembre'];
const m$ = (n: number) => '$' + Number(n || 0).toLocaleString('es-MX', { minimumFractionDigits: 2, maximumFractionDigits: 2 });

type Sug = { titulo: string; detalle: string; prioridad: 'alta' | 'media' | 'baja' };

function reglas(d: any): Sug[] {
  const s: Sug[] = [];
  if (d.sin_cierre > 0) s.push({ prioridad: 'alta', titulo: `${d.sin_cierre} turnos quedaron sin cierre`,
    detalle: 'Fijar una hora límite de corte por turno y que la cajera no pueda abrir el siguiente turno sin completar el anterior. Revisar qué días se repite.' });
  if (d.faltantes > 0) s.push({ prioridad: 'alta', titulo: `${d.faltantes} faltantes por ${m$(d.monto_faltante)}`,
    detalle: 'Revisar con cada cajera sus faltantes, aplicar el reglamento de descuento y hacer conteo de efectivo a mitad del turno los días de más movimiento.' });
  if (d.completados_tarde > 0) s.push({ prioridad: 'media', titulo: `${d.completados_tarde} cortes completados tarde`,
    detalle: 'Recordar el corte 15 minutos antes del cierre del turno y revisar que la cajera tenga el PDF de eOptics a la mano.' });
  if (d.a_destiempo > 0) s.push({ prioridad: 'media', titulo: `${d.a_destiempo} comprobantes a destiempo`,
    detalle: 'Pedir al paciente el comprobante de transferencia en el momento del pago y subirlo en el mismo turno.' });
  if (d.capturas_a_mano > 0) s.push({ prioridad: 'baja', titulo: `${d.capturas_a_mano} capturas a mano`,
    detalle: 'Tomar las fotos de los tickets más de cerca, con buena luz y sin dobleces, o subir el PDF directo de eOptics.' });
  if (d.sin_registro > 0) s.push({ prioridad: 'baja', titulo: `${d.sin_registro} turnos sin registro`,
    detalle: 'Ajustar en el horario los turnos que una caja no trabaja (por ejemplo vespertinos de Morelia o días festivos) para que no se marquen.' });
  if (!s.length) s.push({ prioridad: 'baja', titulo: 'Mes sin eventualidades importantes', detalle: 'Mantener la rutina de cortes y firmas.' });
  return s;
}

let ERR_IA = '';
async function sugerenciasIA(d: any): Promise<Sug[] | null> {
  const api = Deno.env.get('ANTHROPIC_API_KEY');
  if (!api) { ERR_IA = 'sin llave'; return null; }
  const prompt = `Eres el asesor administrativo de una clínica oftalmológica en México (Centro Ocular Especializado).
Estos son los datos de conciliación de caja del mes (cortes de eOptics, depósitos, transferencias por turno y cajera):
${JSON.stringify(d)}
Glosario: "sin_registro" = turno que nadie abrió (puede ser día festivo o caja que no trabaja ese turno); "rechazos_lector" = fotos o PDF que el sistema
no pudo leer o rechazó por fecha o por estar repetidos (no es un equipo); "a_destiempo" = comprobante de otro día; "completados_tarde" = turno sin cierre
que se completó después; "cierres_automaticos" = el sistema cerró el turno porque no se hizo el corte. Los usuarios con rol de Dirección a veces
aparecen como responsables porque cerraron un turno por la cajera.
Escribe de 3 a 6 sugerencias concretas para el Director para resolver y prevenir las eventualidades más importantes.
Menciona cajas, cajeras, días o turnos cuando los datos lo muestren. Lenguaje claro, sin tecnicismos, en español de México.
Responde SOLO con JSON: [{"titulo":"frase corta","detalle":"una o dos oraciones con la acción","prioridad":"alta|media|baja"}]`;
  const pedir = (model: string) => fetch('https://api.anthropic.com/v1/messages', {
    method: 'POST', signal: AbortSignal.timeout(75000),
    headers: { 'x-api-key': api, 'anthropic-version': '2023-06-01', 'content-type': 'application/json' },
    body: JSON.stringify({ model, max_tokens: 3000, messages: [{ role: 'user', content: prompt }] }) });
  try {
    let r = await pedir(Deno.env.get('CAJA_MODELO') || 'claude-sonnet-5-5');
    if (r.status === 404) r = await pedir('claude-sonnet-4-20250514');
    const j = await r.json();
    if (!r.ok) { ERR_IA = 'api ' + r.status + ': ' + (j?.error?.message || ''); return null; }
    const t = (j.content || []).filter((b: any) => b.type === 'text').map((b: any) => b.text).join('').trim()
      .replace(/^```(json)?/i, '').replace(/```$/, '').trim();
    const m = t.match(/\[[\s\S]*\]/);
    const arr = JSON.parse(m ? m[0] : t);
    if (!Array.isArray(arr) || !arr.length) { ERR_IA = 'respuesta vacía'; return null; }
    return arr.slice(0, 6).map((x: any) => ({ titulo: String(x.titulo || '').slice(0, 140), detalle: String(x.detalle || '').slice(0, 500),
      prioridad: ['alta', 'media', 'baja'].includes(x.prioridad) ? x.prioridad : 'media' }));
  } catch (e: any) { ERR_IA = 'excepción: ' + String(e?.message || e); return null; }
}

Deno.serve(async (req: Request) => {
  if (req.method !== 'POST') return json({ ok: true, servicio: 'con-resumen' });
  const { data: k } = await sb.from('con_config').select('valor').eq('clave', 'webhook_key').maybeSingle();
  if (!k?.valor || req.headers.get('x-coe-key') !== k.valor) return json({ ok: false, error: 'No autorizado' }, 401);
  const body = await req.json().catch(() => ({}));
  const mes = /^\d{4}-\d{2}-\d{2}$/.test(String(body.mes || '')) ? String(body.mes) : null;
  if (!mes) return json({ ok: false, error: 'Falta el mes' }, 400);
  const { data: datos, error } = await sb.rpc('_con_resumen_datos', { p_mes: mes });
  if (error || !datos) return json({ ok: false, error: error?.message || 'Sin datos' }, 500);
  ERR_IA = '';
  const ia = await sugerenciasIA(datos);
  const sugerencias = { origen: ia ? 'ia' : 'reglas', lista: ia || reglas(datos), ...(ia ? {} : { error_ia: ERR_IA.slice(0, 300) }) };
  const { error: e2 } = await sb.from('con_resumenes').upsert({ mes, datos, sugerencias, generado: new Date().toISOString() });
  if (e2) return json({ ok: false, error: e2.message }, 500);
  if (body.avisar !== false) {
    const [y, m] = mes.split('-').map(Number);
    const nombre = MESES[m - 1] + ' ' + y;
    const malos = Number(datos.faltantes || 0) + Number(datos.sobrantes || 0) + Number(datos.revisar || 0);
    await sb.rpc('_con_push_texto', {
      p_titulo: `Caja COE · Resumen de ${nombre}`,
      p_cuerpo: `${datos.turnos} turnos: ${datos.cuadrados} cuadraron, ${malos} no cuadraron (faltante ${m$(datos.monto_faltante)}), ` +
                `${datos.sin_cierre} sin cierre, ${datos.completados_tarde} tarde. Sugerencias en Panel → Mensual.`,
      p_tag: 'coe-caja-mes-' + mes });
  }
  return json({ ok: true, mes, origen: sugerencias.origen, n: sugerencias.lista.length, error_ia: ia ? undefined : ERR_IA });
});
