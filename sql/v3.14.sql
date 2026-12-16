-- COE Conciliación · v3.14 · Tableros, acomodo por fecha, avisos escalonados y resumen mensual
-- 1) Acomodo automático: un comprobante con fecha de otro día se mueve solo al turno de ese día (misma caja) si sigue
--    abierto o "Sin cierre". Si ese turno ya cerró, aplica la regla de "a destiempo" (v3.9).
-- 2) con_mi_tablero: tablero de cada cajera (turnos de 7 días + pendientes de 30 días con su avance).
-- 3) con_tablero_direccion: indicadores del día, serie de 30 días, por cajera y por caja.
-- 4) Avisos al iPhone: 19:00 resultado del día; 10:00 lo que sigue sin resolver.
-- 5) Resumen mensual: datos del mes + sugerencias (función con-resumen), día 1 a las 9:00.
-- No borra datos.

-- ---------- 1) Acomodo por fecha ----------
do $$
declare v text; a text;
begin
  v := pg_get_functiondef('_con_procesar(uuid)'::regprocedure);
  a := $a$  if v_doc is not null and v_fecha is not null and v_doc <> v_fecha then
    if e.turno_id is not null and v_tipo in$a$;
  if position('acomodo_por_fecha' in v) = 0 then
    if position(a in v) = 0 then raise exception '_con_procesar: patrón'; end if;
    v := replace(v, a, $n$  -- acomodo_por_fecha: si existe el turno de ese día (misma caja) y sigue abierto o "Sin cierre", el comprobante se mueve ahí
  if v_doc is not null and v_fecha is not null and v_doc <> v_fecha and e.turno_id is not null and v_tipo <> 'corte_dia' then
    declare v_dest uuid; v_hr time; v_orig uuid := e.turno_id;
    begin
      begin v_hr := coalesce(nullif(l->>'hora',''), nullif(l->>'desde',''))::time; exception when others then v_hr := null; end;
      select t2.id into v_dest from con_turnos t2
       where t2.caja_id = t.caja_id and t2.fecha = v_doc and t2.estado in ('abierto','sin_cierre') and t2.id <> t.id
         and (t2.usuario_id = e.usuario_id or t2.responsable_id = e.usuario_id
              or exists (select 1 from con_usuarios uu where uu.id = e.usuario_id and uu.rol in ('admin','contabilidad','supervisor')))
       order by ((t2.abierto_en at time zone 'America/Mexico_City')::time <= coalesce(v_hr, time '23:59')) desc, t2.abierto_en desc
       limit 1;
      if v_dest is not null then
        update con_evidencias set turno_id = v_dest where id = e.id;
        e.turno_id := v_dest;
        select * into t from con_turnos where id = v_dest;
        v_fecha := t.fecha;
        l := l || jsonb_build_object('reubicado_de', v_orig);
        perform _con_log(e.usuario_id, 'comprobante_reubicado', jsonb_build_object('evidencia', e.id, 'de', v_orig, 'a', v_dest, 'fecha_doc', v_doc));
      end if;
    end;
  end if;
$n$ || a);
    execute v;
  end if;
end $$;

-- ---------- 2) Tablero de la cajera ----------
create or replace function con_mi_tablero(p_token uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios; v_hoy date;
begin
  u := _con_sesion(p_token);
  v_hoy := (now() at time zone 'America/Mexico_City')::date;
  return jsonb_build_object('hoy', v_hoy, 'turnos', coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', t.id, 'fecha', t.fecha, 'turno', t.turno, 'caja', c.nombre, 'modo', c.modo_efectivo, 'estado', t.estado,
      'dif_total', t.dif_total, 'abierto_en', t.abierto_en, 'cerrado_en', t.cerrado_en,
      'aclarado', t.aclarado_en is not null, 'enterado', t.enterado_en is not null, 'tarde', t.cierre_tardio_en is not null,
      'eoptics', d.eoptics, 'depositos', d.dep, 'transferencias', d.tr, 'vouchers', d.vo, 'errores', d.err, 'leyendo', d.pend,
      'por_firmar', d.firma, 'destiempo', d.dest,
      'accion', case when t.estado = 'abierto' then 'abrir'
                     when t.estado = 'sin_cierre' then 'completar'
                     when t.estado in ('faltante','sobrante','revisar') and t.enterado_en is null then 'enterado' end)
      order by t.fecha desc, t.abierto_en desc)
    from con_turnos t join con_cajas c on c.id = t.caja_id
    cross join lateral (
      select count(*) filter (where e.tipo = 'eoptics' and e.lectura_estado = 'ok') eoptics,
             count(*) filter (where e.tipo = 'depositador' and e.lectura_estado = 'ok') dep,
             count(*) filter (where e.tipo = 'transferencia' and e.lectura_estado = 'ok') tr,
             count(*) filter (where e.tipo = 'voucher' and e.lectura_estado = 'ok') vo,
             count(*) filter (where e.lectura_estado = 'error') err,
             count(*) filter (where e.lectura_estado = 'pendiente') pend,
             count(*) filter (where e.validacion = 'pendiente' and e.lectura_estado = 'ok') firma,
             count(*) filter (where e.lectura->>'fecha_distinta' = 'true' and e.lectura_estado = 'ok') dest
      from con_evidencias e where e.turno_id = t.id) d
    where coalesce(t.responsable_id, t.usuario_id) = u.id and not t.retroactivo and c.modo_efectivo <> 'pagos'
      and (t.fecha >= v_hoy - 6
           or (t.fecha >= v_hoy - 30 and ((t.estado = 'sin_cierre')
               or (t.estado in ('faltante','sobrante','revisar') and t.enterado_en is null))))), '[]'::jsonb));
end $$;

-- ---------- 3) Tablero de la Dirección ----------
create or replace function con_tablero_direccion(p_token uuid, p_dias int default 30) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios; v_hoy date; v_desde date; r jsonb;
begin
  u := _con_sesion(p_token);
  perform _con_rol(u, 'admin', 'contabilidad');
  v_hoy := (now() at time zone 'America/Mexico_City')::date;
  v_desde := v_hoy - greatest(6, least(coalesce(p_dias, 30), 90)) + 1;
  with tt as (
    select t.*, c.nombre caja, coalesce(uu.nombre, '—') usuario
    from con_turnos t join con_cajas c on c.id = t.caja_id left join con_usuarios uu on uu.id = coalesce(t.responsable_id, t.usuario_id)
    where t.fecha between v_desde and v_hoy and not t.retroactivo and c.modo_efectivo <> 'pagos' and _con_ve_sucursal(u, c.sucursal_id)
  )
  select jsonb_build_object(
    'desde', v_desde, 'hasta', v_hoy,
    'hoy', (select jsonb_build_object(
        'cuadrados', count(*) filter (where estado = 'cuadrado'),
        'no_cuadrados', count(*) filter (where estado in ('faltante','sobrante','revisar')),
        'sin_cierre', count(*) filter (where estado = 'sin_cierre'),
        'abiertos', count(*) filter (where estado = 'abierto'),
        'faltante', coalesce(sum(-dif_total) filter (where estado = 'faltante'), 0))
      from tt where fecha = v_hoy),
    'por_firmar', (select count(*) from con_evidencias e where e.validacion = 'pendiente' and e.lectura_estado = 'ok'),
    'sin_revisar', (select count(*) from tt where revisado_en is null and fecha < v_hoy
                     and (estado in ('sin_cierre','faltante','sobrante','revisar'))),
    'dias', (select jsonb_agg(jsonb_build_object('fecha', d::date,
                'ok', (select count(*) from tt where fecha = d and estado = 'cuadrado'),
                'no_cuadro', (select count(*) from tt where fecha = d and estado in ('faltante','sobrante','revisar')),
                'sin_cierre', (select count(*) from tt where fecha = d and estado = 'sin_cierre'),
                'tarde', (select count(*) from tt where fecha = d and cierre_tardio_en is not null),
                'faltante', (select coalesce(sum(-dif_total), 0) from tt where fecha = d and estado = 'faltante'),
                'sobrante', (select coalesce(sum(dif_total), 0) from tt where fecha = d and estado = 'sobrante')) order by d)
             from generate_series(v_desde, v_hoy, interval '1 day') d),
    'por_cajera', (select coalesce(jsonb_agg(x order by (x->>'problemas')::int desc, x->>'nombre'), '[]') from (
        select jsonb_build_object('nombre', usuario, 'turnos', count(*),
          'no_cuadro', count(*) filter (where estado in ('faltante','sobrante','revisar')),
          'sin_cierre', count(*) filter (where estado = 'sin_cierre'),
          'tarde', count(*) filter (where cierre_tardio_en is not null),
          'faltante', coalesce(sum(-dif_total) filter (where estado = 'faltante'), 0),
          'problemas', count(*) filter (where estado in ('faltante','sobrante','revisar','sin_cierre') or cierre_tardio_en is not null)) x
        from tt group by usuario) q),
    'por_caja', (select coalesce(jsonb_agg(x order by x->>'nombre'), '[]') from (
        select jsonb_build_object('nombre', caja, 'turnos', count(*),
          'no_cuadro', count(*) filter (where estado in ('faltante','sobrante','revisar')),
          'sin_cierre', count(*) filter (where estado = 'sin_cierre'),
          'tarde', count(*) filter (where cierre_tardio_en is not null)) x
        from tt group by caja) q)
  ) into r;
  return r;
end $$;

-- ---------- 4) Avisos escalonados al iPhone ----------
create or replace function _con_push_texto(p_titulo text, p_cuerpo text, p_tag text) returns void
language plpgsql security definer set search_path = public as $$
declare v_lista jsonb;
begin
  select jsonb_agg(jsonb_build_object('usuario_id', u.id, 'title', left(p_titulo, 120), 'body', left(p_cuerpo, 400),
           'tag', p_tag, 'url', 'https://drvillegasta-beep.github.io/coe-conciliacion.html/coe-conciliacion.html'))
    into v_lista from fin_usuarios u where u.rol = 'admin' and u.activo;
  if v_lista is not null then
    perform fin__avisos_disparar(jsonb_build_object('momento', 'caja', 'directo', v_lista));
  end if;
exception when others then null;
end $$;

-- 19:00: resultado del día por caja
create or replace function _con_aviso_cierre_dia() returns text
language plpgsql security definer set search_path = public as $$
declare v_hoy date := (now() at time zone 'America/Mexico_City')::date; v_txt text; v_mal int; v_n int;
begin
  select count(*), count(*) filter (where t.estado not in ('cuadrado')) into v_n, v_mal
    from con_turnos t join con_cajas c on c.id = t.caja_id where t.fecha = v_hoy and c.modo_efectivo <> 'pagos' and not t.retroactivo;
  if v_n = 0 then return null; end if;
  select string_agg(linea, ' · ' order by caja) into v_txt from (
    select c.nombre caja, c.nombre || ': ' || string_agg(
      case t.turno when 'matutino' then 'Mat ' when 'vespertino' then 'Vesp ' else 'Com ' end ||
      case t.estado when 'cuadrado' then '✓' when 'faltante' then 'falta ' || _con_m(abs(t.dif_total))
                    when 'sobrante' then 'sobra ' || _con_m(t.dif_total) when 'revisar' then 'revisar'
                    when 'sin_cierre' then 'SIN CIERRE' when 'abierto' then 'ABIERTO' else t.estado end, ', ' order by t.abierto_en) linea
    from con_turnos t join con_cajas c on c.id = t.caja_id
    where t.fecha = v_hoy and c.modo_efectivo <> 'pagos' and not t.retroactivo group by c.nombre) q;
  perform _con_push_texto(
    case when v_mal > 0 then '🔴 PRIORITARIA · Cierre ' || to_char(v_hoy,'DD/MM') || ': ' || v_mal || ' por resolver'
         else '✅ Caja COE · Cierre ' || to_char(v_hoy,'DD/MM') || ': todo cuadró' end,
    v_txt, 'coe-caja-dia-' || v_hoy);
  return v_txt;
end $$;

-- 10:00: lo que sigue sin resolver de días anteriores (últimos 7 días)
create or replace function _con_aviso_pendientes() returns text
language plpgsql security definer set search_path = public as $$
declare v_hoy date := (now() at time zone 'America/Mexico_City')::date; v_n int; v_txt text; v_f int;
begin
  select count(*), string_agg(to_char(t.fecha,'DD/MM') || ' ' || c.nombre || ' ' ||
           case t.estado when 'sin_cierre' then 'sin cierre' when 'faltante' then 'falta ' || _con_m(abs(t.dif_total))
                         when 'sobrante' then 'sobra ' || _con_m(t.dif_total) else 'revisar' end, ' · ' order by t.fecha, c.nombre)
    into v_n, v_txt
  from con_turnos t join con_cajas c on c.id = t.caja_id
  where t.fecha between v_hoy - 7 and v_hoy - 1 and c.modo_efectivo <> 'pagos' and not t.retroactivo
    and t.revisado_en is null and t.estado in ('sin_cierre','faltante','sobrante','revisar');
  select count(*) into v_f from con_evidencias e where e.validacion = 'pendiente' and e.lectura_estado = 'ok';
  if coalesce(v_n,0) = 0 and coalesce(v_f,0) = 0 then return null; end if;
  perform _con_push_texto('🔴 PRIORITARIA · Recordatorio: ' || coalesce(v_n,0) || ' corte(s) sin resolver' ||
                          case when v_f > 0 then ' y ' || v_f || ' firma(s)' else '' end,
                          coalesce(v_txt, 'Comprobantes esperando su firma en Panel → Hoy.'), 'coe-caja-recordatorio-' || v_hoy);
  return v_txt;
end $$;

-- ---------- 5) Resumen mensual ----------
create table if not exists con_resumenes (
  mes date primary key,
  datos jsonb not null,
  sugerencias jsonb,
  generado timestamptz not null default now()
);
alter table con_resumenes enable row level security;

create or replace function _con_resumen_datos(p_mes date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_ini date := date_trunc('month', p_mes)::date; v_fin date := (date_trunc('month', p_mes) + interval '1 month - 1 day')::date; r jsonb;
begin
  with tt as (
    select t.*, c.nombre caja, coalesce(uu.nombre, '—') usuario
    from con_turnos t join con_cajas c on c.id = t.caja_id left join con_usuarios uu on uu.id = coalesce(t.responsable_id, t.usuario_id)
    where t.fecha between v_ini and v_fin and not t.retroactivo and c.modo_efectivo <> 'pagos'
  ), ev as (
    select e.* from con_evidencias e join tt on tt.id = e.turno_id
  ), al as (
    select a.* from con_alertas a where a.fecha between v_ini and v_fin
  )
  select jsonb_build_object(
    'mes', v_ini, 'desde', v_ini, 'hasta', v_fin,
    'turnos', (select count(*) from tt),
    'cuadrados', (select count(*) from tt where estado = 'cuadrado'),
    'faltantes', (select count(*) from tt where estado = 'faltante'),
    'monto_faltante', (select coalesce(sum(-dif_total), 0) from tt where estado = 'faltante'),
    'sobrantes', (select count(*) from tt where estado = 'sobrante'),
    'monto_sobrante', (select coalesce(sum(dif_total), 0) from tt where estado = 'sobrante'),
    'revisar', (select count(*) from tt where estado = 'revisar'),
    'sin_cierre', (select count(*) from tt where estado = 'sin_cierre'),
    'completados_tarde', (select count(*) from tt where cierre_tardio_en is not null),
    'sin_registro', (select count(*) from al where tipo = 'turno_sin_registro'),
    'cierres_automaticos', (select count(*) from al where tipo = 'cierre_automatico'),
    'fondos_no_coinciden', (select count(*) from al where tipo = 'fondo_apertura'),
    'a_destiempo', (select count(*) from ev where lectura->>'fecha_distinta' = 'true' and lectura_estado = 'ok'),
    'capturas_a_mano', (select count(*) from ev where lectura->>'manual' = 'true' and lectura_estado = 'ok'),
    'no_aprobados', (select count(*) from ev where validacion = 'rechazada'),
    'sin_firma', (select count(*) from ev where validacion = 'pendiente' and lectura_estado = 'ok'),
    'rechazos_lector', (select count(*) from ev where lectura_estado in ('rechazado','error')),
    'por_cajera', (select coalesce(jsonb_agg(x order by (x->>'problemas')::int desc), '[]') from (
        select jsonb_build_object('nombre', usuario, 'turnos', count(*),
          'faltantes', count(*) filter (where estado = 'faltante'), 'monto_faltante', coalesce(sum(-dif_total) filter (where estado = 'faltante'), 0),
          'sobrantes', count(*) filter (where estado = 'sobrante'),
          'sin_cierre', count(*) filter (where estado = 'sin_cierre'), 'tarde', count(*) filter (where cierre_tardio_en is not null),
          'problemas', count(*) filter (where estado in ('faltante','sobrante','revisar','sin_cierre') or cierre_tardio_en is not null)) x
        from tt group by usuario) q),
    'por_caja', (select coalesce(jsonb_agg(x order by x->>'nombre'), '[]') from (
        select jsonb_build_object('nombre', caja, 'turnos', count(*),
          'no_cuadro', count(*) filter (where estado in ('faltante','sobrante','revisar')),
          'sin_cierre', count(*) filter (where estado = 'sin_cierre'), 'tarde', count(*) filter (where cierre_tardio_en is not null)) x
        from tt group by caja) q),
    'por_dia_semana', (select coalesce(jsonb_object_agg(dia, n), '{}') from (
        select (array['lunes','martes','miércoles','jueves','viernes','sábado','domingo'])[extract(isodow from fecha)::int] dia, count(*) n from tt
        where estado in ('faltante','sobrante','revisar','sin_cierre') group by 1) q),
    'por_turno', (select coalesce(jsonb_object_agg(turno, n), '{}') from (
        select turno, count(*) n from tt where estado in ('faltante','sobrante','revisar','sin_cierre') group by 1) q)
  ) into r;
  return r;
end $$;

create or replace function _con_resumen_disparar(p_mes date) returns bigint
language plpgsql security definer set search_path = public, extensions as $$
declare v_key text; v_req bigint;
begin
  select valor into v_key from con_config where clave = 'webhook_key';
  select net.http_post(url := 'https://ckjkdenwqicdjvodflba.supabase.co/functions/v1/con-resumen',
    body := jsonb_build_object('mes', date_trunc('month', p_mes)::date),
    headers := jsonb_build_object('Content-Type','application/json','x-coe-key', coalesce(v_key,'')),
    timeout_milliseconds := 90000) into v_req;
  return v_req;
end $$;

create or replace function con_resumen_mes(p_token uuid, p_mes date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios; r con_resumenes; v_mes date := date_trunc('month', p_mes)::date;
begin
  u := _con_sesion(p_token);
  perform _con_rol(u, 'admin', 'contabilidad');
  select * into r from con_resumenes where mes = v_mes;
  return jsonb_build_object('mes', v_mes, 'datos', coalesce(r.datos, _con_resumen_datos(v_mes)),
                            'sugerencias', r.sugerencias, 'generado', r.generado, 'guardado', r.mes is not null);
end $$;

create or replace function con_resumen_generar(p_token uuid, p_mes date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios;
begin
  u := _con_sesion(p_token);
  perform _con_rol(u, 'admin', 'contabilidad');
  perform _con_resumen_disparar(p_mes);
  return jsonb_build_object('ok', true);
end $$;

-- Permisos
do $$
declare f text;
begin
  foreach f in array array['_con_push_texto(text,text,text)','_con_aviso_cierre_dia()','_con_aviso_pendientes()',
                           '_con_resumen_datos(date)','_con_resumen_disparar(date)'] loop
    execute format('revoke execute on function %s from public, anon, authenticated', f);
  end loop;
  grant execute on function _con_resumen_datos(date) to service_role;
  grant execute on function _con_push_texto(text,text,text) to service_role;
  foreach f in array array['con_mi_tablero(uuid)','con_tablero_direccion(uuid,integer)','con_resumen_mes(uuid,date)',
                           'con_resumen_generar(uuid,date)'] loop
    execute format('revoke execute on function %s from public, authenticated', f);
    execute format('grant execute on function %s to anon', f);
  end loop;
end $$;
revoke all on con_resumenes from anon, authenticated;
grant all on con_resumenes to service_role;

-- Horarios (UTC; México = UTC-6). Lunes a sábado.
-- cron.schedule con el mismo nombre actualiza el trabajo existente
select cron.schedule('coe-con-cierre-dia-1900', '0 1 * * 0,2,3,4,5,6', 'select public._con_aviso_cierre_dia()');
select cron.schedule('coe-con-recordatorio-1000', '0 16 * * 1-6', 'select public._con_aviso_pendientes()');
select cron.schedule('coe-con-resumen-mensual', '0 15 1 * *',
  $c$select public._con_resumen_disparar(((date_trunc('month', now() at time zone 'America/Mexico_City') - interval '1 month'))::date)$c$);

-- ---------- Ajustes aplicados después (migración con_v3_14_c_resumen_avisar_cron) ----------
-- _con_resumen_disparar(p_mes date, p_avisar boolean default true): el botón del panel genera sin mandar aviso (false);
-- el cron del día 1 sí avisa. Los tres cron usan la versión de 2 parámetros.
