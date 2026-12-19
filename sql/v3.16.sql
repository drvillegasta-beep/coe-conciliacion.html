-- COE Conciliación · v3.16 · Faltantes con aclaración a Contabilidad, escalamiento hasta fin de mes,
-- mapa del mes y avisos de Telegram grandes (problemas) y pequeños (cuadró).
-- No borra datos.

-- 1) Aclaración de faltante/sobrante por la responsable (aunque sea otro día) → avisa a Contabilidad
alter table con_turnos add column if not exists contabilidad_avisada_en timestamptz;

create or replace function con_aclarar_faltante(p_token uuid, p_turno uuid, p_texto text, p_pin text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios; t con_turnos; v_err text;
begin
  u := _con_sesion(p_token);
  select * into t from con_turnos where id = p_turno for update;
  if not found or (coalesce(t.responsable_id, t.usuario_id) <> u.id and u.rol not in ('admin','contabilidad')) then
    raise exception 'Turno no encontrado.';
  end if;
  if t.estado not in ('faltante','sobrante','revisar') then raise exception 'Este turno no tiene diferencia.'; end if;
  if t.aclarado_en is not null then raise exception 'Este turno ya está aclarado.'; end if;
  if length(coalesce(trim(p_texto),'')) < 10 then raise exception 'Explica con detalle qué pasó con la diferencia.'; end if;
  v_err := _con_pin(u.id, p_pin);
  if v_err is not null then return jsonb_build_object('ok', false, 'error', v_err); end if;
  update con_turnos set aclaracion = trim(p_texto), aclarado_en = now(), enterado_en = coalesce(enterado_en, now()),
         contabilidad_avisada_en = now() where id = t.id;
  perform _con_alerta('aclaracion_faltante', t.id,
    _con_etiqueta(t.id) || ': ' || u.nombre || ' aclaró ' ||
    case t.estado when 'faltante' then 'el FALTANTE de ' || _con_m(abs(t.dif_total)) when 'sobrante' then 'el sobrante de ' || _con_m(t.dif_total)
                  else 'la diferencia' end || '. Aclaración para Contabilidad: ' || trim(p_texto));
  perform _con_log(u.id, 'aclarar_faltante', jsonb_build_object('turno', t.id, 'dif_total', t.dif_total));
  return jsonb_build_object('ok', true);
end $$;

-- Pendientes de la cajera: un faltante queda pendiente hasta que lo aclare (antes bastaba con firmar enterada)
create or replace function con_mis_pendientes(p_token uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios;
begin
  u := _con_sesion(p_token);
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', t.id, 'fecha', t.fecha, 'turno', t.turno, 'caja', c.nombre, 'estado', t.estado,
      'dif_total', t.dif_total, 'justificacion', t.justificacion,
      'accion', case when t.estado = 'sin_cierre' then 'aclarar' else 'aclarar_faltante' end) order by t.fecha, t.abierto_en)
    from con_turnos t join con_cajas c on c.id = t.caja_id
    where coalesce(t.responsable_id, t.usuario_id) = u.id and t.fecha >= current_date - 45 and not t.retroactivo
      and t.revisado_en is null and t.aclarado_en is null
      and t.estado in ('sin_cierre','faltante','sobrante','revisar')), '[]'::jsonb);
end $$;

-- Tablero de la cajera: la acción de un faltante es aclarar
do $$
declare v text; a text;
begin
  v := pg_get_functiondef('con_mi_tablero(uuid)'::regprocedure);
  a := $a$when t.estado in ('faltante','sobrante','revisar') and t.enterado_en is null then 'enterado' end)$a$;
  if position(a in v) > 0 then
    v := replace(v, a, $n$when t.estado in ('faltante','sobrante','revisar') and t.aclarado_en is null and t.revisado_en is null then 'aclarar_faltante' end)$n$);
    v := replace(v, $a$(t.estado in ('faltante','sobrante','revisar') and t.enterado_en is null)$a$,
                    $n$(t.estado in ('faltante','sobrante','revisar') and t.aclarado_en is null and t.revisado_en is null)$n$);
    v := replace(v, $a$'tarde', t.cierre_tardio_en is not null,$a$,
                    $n$'tarde', t.cierre_tardio_en is not null, 'aclaracion', t.aclaracion, 'aclarado_en', t.aclarado_en,$n$);
    execute v;
  end if;
end $$;

-- 2) Lista de faltantes para el tablero de la Dirección/Contabilidad (últimos 60 días)
create or replace function con_faltantes(p_token uuid, p_dias int default 60) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios;
begin
  u := _con_sesion(p_token);
  perform _con_rol(u, 'admin', 'contabilidad');
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', t.id, 'fecha', t.fecha, 'turno', t.turno, 'caja', c.nombre, 'estado', t.estado, 'monto', abs(t.dif_total),
      'responsable', coalesce(uu.nombre, '—'), 'justificacion', t.justificacion, 'aclaracion', t.aclaracion,
      'aclarado_en', t.aclarado_en, 'contabilidad_avisada_en', t.contabilidad_avisada_en,
      'revisado_en', t.revisado_en, 'revisado_por', (select nombre from con_usuarios where id = t.revisado_por),
      'dias', (now() at time zone 'America/Mexico_City')::date - t.fecha)
      order by (t.revisado_en is not null), (t.aclarado_en is not null), t.fecha desc)
    from con_turnos t join con_cajas c on c.id = t.caja_id
    left join con_usuarios uu on uu.id = coalesce(t.responsable_id, t.usuario_id)
    where t.estado in ('faltante','sobrante') and not t.retroactivo and c.modo_efectivo <> 'pagos'
      and t.fecha >= (now() at time zone 'America/Mexico_City')::date - greatest(7, least(coalesce(p_dias,60), 180))
      and _con_ve_sucursal(u, c.sucursal_id)), '[]'::jsonb);
end $$;

-- 3) Mapa del mes: cada turno de cada caja por día (para la gráfica día × turno)
create or replace function con_mapa_mes(p_token uuid, p_mes date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios; v_ini date := date_trunc('month', p_mes)::date; v_fin date := (date_trunc('month', p_mes) + interval '1 month - 1 day')::date;
begin
  u := _con_sesion(p_token);
  perform _con_rol(u, 'admin', 'contabilidad');
  return jsonb_build_object('desde', v_ini, 'hasta', v_fin,
    'turnos', coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'fecha', t.fecha, 'turno', t.turno, 'caja', c.nombre,
        'estado', t.estado, 'dif', t.dif_total, 'tarde', t.cierre_tardio_en is not null, 'responsable', uu.nombre,
        'aclarado', t.aclarado_en is not null, 'revisado', t.revisado_en is not null))
      from con_turnos t join con_cajas c on c.id = t.caja_id left join con_usuarios uu on uu.id = coalesce(t.responsable_id, t.usuario_id)
      where t.fecha between v_ini and v_fin and not t.retroactivo and c.modo_efectivo <> 'pagos' and _con_ve_sucursal(u, c.sucursal_id)), '[]'),
    'sin_registro', coalesce((select jsonb_agg(jsonb_build_object('fecha', a.fecha, 'turno', a.turno, 'caja', c.nombre))
      from con_alertas a join con_cajas c on c.id = a.caja_id
      where a.tipo = 'turno_sin_registro' and a.fecha between v_ini and v_fin and c.modo_efectivo <> 'pagos'
        and _con_ve_sucursal(u, c.sucursal_id)), '[]'));
end $$;

-- 4) Telegram con formato: grande para problemas, pequeño para "cuadró"
create or replace function _con_tg_esc(p text) returns text language sql immutable as $$
  select replace(replace(replace(coalesce(p,''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;')
$$;

create or replace function _con_telegram(p_texto text, p_html boolean) returns bigint
language plpgsql security definer set search_path = public, extensions as $$
declare v_key text; v_req bigint;
begin
  if coalesce((select valor from con_config where clave = 'telegram_activo'), 'si') = 'no' then return null; end if;
  select valor into v_key from con_config where clave = 'webhook_key';
  select net.http_post(url := 'https://ckjkdenwqicdjvodflba.supabase.co/functions/v1/con-telegram',
    body := jsonb_build_object('texto', p_texto, 'html', p_html),
    headers := jsonb_build_object('Content-Type','application/json','x-coe-key', coalesce(v_key,'')),
    timeout_milliseconds := 30000) into v_req;
  return v_req;
exception when others then return null;
end $$;
-- La versión de un solo parámetro (texto simple) sigue funcionando
create or replace function _con_telegram(p_texto text) returns bigint
language plpgsql security definer set search_path = public as $$ begin return _con_telegram(p_texto, false); end $$;

-- Mensaje de Telegram de una alerta: grande y con la acción para faltantes y turnos sin cerrar
create or replace function _con_tg_alerta(a con_alertas, p_tit text) returns void
language plpgsql security definer set search_path = public as $$
declare t con_turnos; v_caja text; v_resp text; v_et text; v_txt text;
begin
  if a.turno_id is not null then
    select * into t from con_turnos where id = a.turno_id;
    select c.nombre into v_caja from con_cajas c where c.id = t.caja_id;
    select nombre into v_resp from con_usuarios where id = coalesce(t.responsable_id, t.usuario_id);
    v_et := _con_tg_esc(v_caja) || ' · ' || initcap(t.turno) || ' ' || to_char(t.fecha, 'DD/MM');
  end if;
  if a.tipo in ('diferencia','aclaracion') and t.estado = 'faltante' then
    v_txt := '🚨🚨 <b>FALTANTE ' || _con_m(abs(t.dif_total)) || '</b> 🚨🚨' || E'\n' ||
             '<b>' || v_et || '</b>' || E'\n' || 'Responsable: <b>' || _con_tg_esc(coalesce(v_resp,'—')) || '</b>' || E'\n\n' ||
             _con_tg_esc(a.mensaje) || E'\n\n' || '👉 <b>Acción:</b> la responsable debe aclarar y avisar a Contabilidad. Revísalo en el Tablero.';
  elsif a.tipo in ('diferencia','aclaracion') and t.estado in ('sobrante','revisar') then
    v_txt := '⚠️ <b>' || case t.estado when 'sobrante' then 'SOBRANTE ' || _con_m(t.dif_total) else 'NO CUADRÓ' end || '</b>' || E'\n' ||
             '<b>' || v_et || '</b> · ' || _con_tg_esc(coalesce(v_resp,'—')) || E'\n' || _con_tg_esc(a.mensaje);
  elsif a.tipo in ('cierre_automatico','turno_sin_cerrar','cierre_pendiente') then
    v_txt := '⛔⛔ <b>' || case a.tipo when 'turno_sin_cerrar' then 'TURNO SIN CERRAR' else 'NO SE HIZO EL CORTE' end || '</b> ⛔⛔' || E'\n' ||
             coalesce('<b>' || v_et || '</b>' || E'\n' || 'Responsable: <b>' || _con_tg_esc(coalesce(v_resp,'—')) || '</b>' || E'\n\n', '') ||
             _con_tg_esc(a.mensaje) || E'\n\n' || '👉 <b>Acción:</b> pedir el motivo y que complete el corte hoy.';
  elsif a.tipo = 'aclaracion_faltante' then
    v_txt := '📝 <b>Aclaración de faltante para Contabilidad</b>' || E'\n' || _con_tg_esc(a.mensaje);
  else
    v_txt := '<b>' || _con_tg_esc(p_tit) || '</b>' || E'\n' || _con_tg_esc(a.mensaje);
  end if;
  perform _con_telegram(v_txt, true);
exception when others then null;
end $$;

create or replace function _con_push(p_alerta uuid) returns void
language plpgsql security definer set search_path = public as $$
declare a con_alertas; v_tipos text; v_tit text; v_lista jsonb; v_pri boolean;
begin
  select * into a from con_alertas where id = p_alerta;
  if not found then return; end if;
  select valor into v_tipos from con_config where clave = 'push_tipos';
  v_tipos := coalesce(nullif(trim(v_tipos),''),
    'diferencia,aclaracion,turno_sin_cerrar,cierre_automatico,cierre_pendiente,fecha_distinta,captura_manual,captura_rechazada,cierre_dia_tardio');
  if not (a.tipo = any(string_to_array(replace(v_tipos,' ',''), ',')) or a.tipo = 'aclaracion_faltante') then return; end if;
  v_pri := _con_alerta_prioritaria(a.tipo);
  v_tit := case when v_pri then '🔴 PRIORITARIA · ' else 'Caja COE · ' end || case a.tipo
    when 'diferencia' then 'Turno no cuadrado' when 'aclaracion' then 'Turno no cuadrado'
    when 'aclaracion_faltante' then 'Aclaración de faltante'
    when 'fondo_apertura' then 'Fondo no coincide'
    when 'turno_sin_cerrar' then 'Turno sin cerrar' when 'turno_sin_registro' then 'Turno sin registro'
    when 'cierre_automatico' then 'Turno cerrado sin corte'
    when 'cierre_pendiente' then 'Turno cerrado por supervisión' when 'fecha_distinta' then 'Comprobante a destiempo'
    when 'captura_manual' then 'Captura a mano por firmar' when 'captura_rechazada' then 'Comprobante no aprobado'
    when 'cierre_dia_tardio' then 'Cierre del día tardío' when 'ingreso_rechazado' then 'Ingreso no reconocido'
    else replace(a.tipo,'_',' ') end;
  perform _con_tg_alerta(a, v_tit);
  select jsonb_agg(jsonb_build_object('usuario_id', u.id, 'title', v_tit, 'body', left(a.mensaje, 400),
           'tag', 'coe-caja-' || a.id, 'url', 'https://drvillegasta-beep.github.io/coe-conciliacion.html/coe-conciliacion.html'))
    into v_lista from fin_usuarios u where u.rol = 'admin' and u.activo;
  if v_lista is null then return; end if;
  perform fin__avisos_disparar(jsonb_build_object('momento', 'caja', 'directo', v_lista));
exception when others then null;
end $$;

-- Aviso pequeño cuando un turno cuadra
create or replace function _con_trg_cuadro() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_caja text; v_resp text;
begin
  if new.estado = 'cuadrado' and old.estado is distinct from 'cuadrado' and not new.retroactivo then
    select c.nombre into v_caja from con_cajas c where c.id = new.caja_id and c.modo_efectivo <> 'pagos';
    if v_caja is null then return null; end if;
    select nombre into v_resp from con_usuarios where id = coalesce(new.responsable_id, new.usuario_id);
    perform _con_telegram('✓ ' || v_caja || ' · ' || initcap(new.turno) || ' ' || to_char(new.fecha,'DD/MM') || ' cuadró' ||
                          coalesce(' (' || split_part(initcap(v_resp), ' ', 1) || ')', ''), false);
  end if;
  return null;
exception when others then return null;
end $$;
do $$ begin
  if not exists (select 1 from pg_trigger where tgname = 'con_turnos_cuadro' and tgrelid = 'con_turnos'::regclass) then
    create trigger con_turnos_cuadro after update of estado on con_turnos for each row execute function _con_trg_cuadro();
  end if;
end $$;

-- 5) Escalamiento hasta resolver antes de fin de mes (10:00 y 15:00)
create or replace function _con_aviso_pendientes() returns text
language plpgsql security definer set search_path = public as $$
declare v_hoy date := (now() at time zone 'America/Mexico_City')::date; v_fin date; v_n int; v_txt text; v_html text; v_f int; v_quedan int;
begin
  v_fin := (date_trunc('month', v_hoy) + interval '1 month - 1 day')::date;
  v_quedan := v_fin - v_hoy;
  select count(*),
    string_agg(to_char(t.fecha,'DD/MM') || ' ' || c.nombre || ' ' || initcap(t.turno) || ' · ' ||
      case t.estado when 'sin_cierre' then 'sin cierre' when 'faltante' then 'falta ' || _con_m(abs(t.dif_total))
                    when 'sobrante' then 'sobra ' || _con_m(t.dif_total) else 'revisar' end ||
      ' · ' || coalesce(split_part(initcap(uu.nombre),' ',1),'—') || ' (' || (v_hoy - t.fecha) || ' d)', E'\n' order by t.fecha, c.nombre),
    string_agg(case when v_hoy - t.fecha >= 3 then '🔴 ' else '• ' end || '<b>' || to_char(t.fecha,'DD/MM') || ' ' || _con_tg_esc(c.nombre) || ' ' || initcap(t.turno) || '</b> · ' ||
      case t.estado when 'sin_cierre' then '<b>SIN CIERRE</b>' when 'faltante' then '<b>FALTA ' || _con_m(abs(t.dif_total)) || '</b>'
                    when 'sobrante' then 'sobra ' || _con_m(t.dif_total) else 'revisar' end ||
      ' · ' || _con_tg_esc(coalesce(initcap(uu.nombre),'—')) || ' · ' || (v_hoy - t.fecha) || ' día(s)' ||
      case when t.estado = 'sin_cierre' and t.aclarado_en is null then ' · sin motivo' else '' end, E'\n' order by t.fecha, c.nombre)
    into v_n, v_txt, v_html
  from con_turnos t join con_cajas c on c.id = t.caja_id left join con_usuarios uu on uu.id = coalesce(t.responsable_id, t.usuario_id)
  where t.fecha between date_trunc('month', v_hoy - 5)::date and v_hoy - 1 and c.modo_efectivo <> 'pagos' and not t.retroactivo
    and t.revisado_en is null and t.aclarado_en is null and t.estado in ('sin_cierre','faltante','sobrante','revisar');
  select count(*) into v_f from con_evidencias e where e.validacion = 'pendiente' and e.lectura_estado = 'ok';
  if coalesce(v_n,0) = 0 and coalesce(v_f,0) = 0 then return null; end if;
  if v_n > 0 then
    perform _con_telegram(
      case when v_quedan <= 3 then '⚠️⚠️ <b>CIERRE DE MES EN ' || v_quedan || ' DÍA(S)</b> ⚠️⚠️' || E'\n' else '' end ||
      '🔴 <b>ESCALAMIENTO · ' || v_n || ' corte(s) sin resolver</b>' || E'\n\n' || v_html || E'\n\n' ||
      '👉 Cada responsable debe dar el motivo o aclarar y completar su corte. Se repite este aviso hasta resolverlo.' ||
      case when v_f > 0 then E'\n' || '✍️ Además ' || v_f || ' comprobante(s) esperan firma de Dirección.' else '' end, true);
  end if;
  perform fin__avisos_disparar(jsonb_build_object('momento', 'caja', 'directo',
    (select jsonb_agg(jsonb_build_object('usuario_id', u.id,
        'title', '🔴 PRIORITARIA · ' || coalesce(v_n,0) || ' corte(s) sin resolver' || case when v_f > 0 then ' y ' || v_f || ' firma(s)' else '' end,
        'body', left(coalesce(v_txt, 'Comprobantes esperando su firma en Panel → Hoy.'), 400),
        'tag', 'coe-caja-recordatorio-' || v_hoy || '-' || extract(hour from now()),
        'url', 'https://drvillegasta-beep.github.io/coe-conciliacion.html/coe-conciliacion.html'))
     from fin_usuarios u where u.rol = 'admin' and u.activo)));
  return v_txt;
exception when others then return null;
end $$;

select cron.schedule('coe-con-recordatorio-1500', '0 21 * * 1-6', 'select public._con_aviso_pendientes()');

-- Permisos
do $$
declare f text;
begin
  foreach f in array array['_con_tg_esc(text)','_con_telegram(text,boolean)','_con_telegram(text)','_con_tg_alerta(con_alertas,text)','_con_push(uuid)',
                           '_con_trg_cuadro()','_con_aviso_pendientes()'] loop
    execute format('revoke execute on function %s from public, anon, authenticated', f);
  end loop;
  foreach f in array array['con_aclarar_faltante(uuid,uuid,text,text)','con_mis_pendientes(uuid)','con_faltantes(uuid,integer)',
                           'con_mapa_mes(uuid,date)'] loop
    execute format('revoke execute on function %s from public, authenticated', f);
    execute format('grant execute on function %s to anon', f);
  end loop;
end $$;
