-- v3.19 · Calendario de la cajera, recordar firma al Dr., consejos personalizados, "Ver como" (solo lectura)

update con_config set valor = valor || ',recordatorio_firma'
 where clave = 'push_tipos' and valor not like '%recordatorio_firma%';

-- Calendario del mes de la cajera: qué le toca a ella y qué espera al Dr.
create or replace function con_mi_calendario(p_token uuid, p_mes date default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios; v_hoy date := (now() at time zone 'America/Mexico_City')::date;
        v_ini date; v_fin date;
begin
  u := _con_sesion(p_token);
  v_ini := date_trunc('month', coalesce(p_mes, v_hoy))::date;
  v_fin := (v_ini + interval '1 month - 1 day')::date;
  return jsonb_build_object('hoy', v_hoy, 'desde', v_ini, 'hasta', v_fin,
    'turnos', coalesce((select jsonb_agg(x order by x->>'fecha', x->>'abierto_en') from (
      select jsonb_build_object('id', t.id, 'fecha', t.fecha, 'turno', t.turno, 'caja', c.nombre, 'estado', t.estado,
        'dif_total', t.dif_total, 'abierto_en', t.abierto_en,
        'aclarado', t.aclarado_en is not null, 'revisado', t.revisado_en is not null,
        'por_firmar', (select count(*) from con_evidencias e where e.turno_id = t.id and e.validacion = 'pendiente' and e.lectura_estado = 'ok'),
        'cu_pend', t.corte_unico_id = t.id and t.corte_unico_aut_en is null,
        'manual', (select e.estado from con_entregas e where e.turno_id = t.id),
        'recordado', (select max(a.creada) from con_alertas a where a.turno_id = t.id and a.tipo = 'recordatorio_firma')) x
      from con_turnos t join con_cajas c on c.id = t.caja_id
      where coalesce(t.responsable_id, t.usuario_id) = u.id and t.fecha between v_ini and v_fin
        and not t.retroactivo and t.estado <> 'retro') q), '[]'::jsonb));
end $$;

-- La cajera le recuerda al Dr. que algo espera su firma (máximo una vez al día por turno)
create or replace function con_recordar_firma(p_token uuid, p_turno uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios; t con_turnos; v_que text; v_n int;
begin
  u := _con_sesion(p_token);
  select * into t from con_turnos where id = p_turno;
  if not found then raise exception 'Turno no encontrado.'; end if;
  if coalesce(t.responsable_id, t.usuario_id) <> u.id then raise exception 'Solo la responsable del turno puede recordarlo.'; end if;
  if exists (select 1 from con_alertas where turno_id = t.id and tipo = 'recordatorio_firma' and creada > now() - interval '20 hours') then
    raise exception 'Ya se le recordó hoy al Dr. Puedes volver a recordarle mañana.';
  end if;
  select count(*) into v_n from con_evidencias e where e.turno_id = t.id and e.validacion = 'pendiente' and e.lectura_estado = 'ok';
  v_que := concat_ws('; ',
    case when t.aclarado_en is not null and t.revisado_en is null and t.estado in ('faltante','sobrante','revisar','sin_cierre')
         then 'su aclaración espera revisión' end,
    case when v_n > 0 then v_n || ' comprobante(s) esperan su firma' end,
    case when t.corte_unico_id = t.id and t.corte_unico_aut_en is null then 'el corte único espera autorización' end);
  if coalesce(v_que,'') = '' then raise exception 'Este turno no tiene nada pendiente de la Dirección.'; end if;
  perform _con_alerta('recordatorio_firma', t.id, _con_etiqueta(t.id) || ': ' || u.nombre || ' le recuerda que ' || v_que || '.');
  perform _con_log(u.id, 'recordar_firma', jsonb_build_object('turno', t.id));
  return jsonb_build_object('ok', true);
end $$;

-- Consejos personalizados según los errores de las últimas 4 semanas
create or replace function con_mis_sugerencias(p_token uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios; v_desde date := (now() at time zone 'America/Mexico_City')::date - 28;
  n_eo int; n_auto int; n_dep int; n_dest int; n_tarde int; n_sc int; n_falt int; n_fondo int; n_turnos int; n_ok int; r jsonb := '[]'::jsonb;
begin
  u := _con_sesion(p_token);
  select count(*), count(*) filter (where estado in ('cuadrado','agrupado')), count(*) filter (where cierre_tardio_en is not null),
         count(*) filter (where estado = 'sin_cierre'), count(*) filter (where estado in ('faltante','sobrante','revisar'))
    into n_turnos, n_ok, n_tarde, n_sc, n_falt
    from con_turnos t join con_cajas c on c.id = t.caja_id
   where coalesce(t.responsable_id, t.usuario_id) = u.id and t.fecha >= v_desde and not t.retroactivo and c.modo_efectivo <> 'pagos';
  select count(*) filter (where tipo = 'eoptics' and lectura_estado in ('descartado','rechazado')),
         count(*) filter (where tipo = 'auto' and lectura_estado in ('descartado','rechazado','error')),
         count(*) filter (where tipo = 'depositador' and lectura_estado in ('descartado','rechazado')),
         count(*) filter (where lectura->>'fecha_distinta' = 'true')
    into n_eo, n_auto, n_dep, n_dest
    from con_evidencias e where e.usuario_id = u.id and e.creado >= v_desde;
  select count(*) into n_fondo from con_alertas a join con_turnos t on t.id = a.turno_id
   where a.tipo = 'fondo_apertura' and t.usuario_id = u.id and a.creada >= v_desde;

  if n_sc > 0 then r := r || jsonb_build_object('t', 'Nunca dejes el turno sin cerrar',
     'x', 'Si no tienes el corte, usa “Pausar” (para hacer un solo corte al final del día) o el “Cierre manual” si falta el ticket del depositador.',
     'd', n_sc || ' turno(s) sin cierre en 4 semanas'); end if;
  if n_falt > 0 then r := r || jsonb_build_object('t', 'Revisa el paso 3 antes de firmar',
     'x', 'Si el resultado no dice “Cuadra”, busca el comprobante que falta (voucher, transferencia o depósito) antes de firmar.',
     'd', n_falt || ' corte(s) que no cuadraron'); end if;
  if n_eo >= 2 then r := r || jsonb_build_object('t', 'Sube el corte de eOptics una sola vez',
     'x', 'Imprímelo al final de tu turno y súbelo una vez. Revisa que la fecha y el turno sean los de hoy.',
     'd', n_eo || ' corte(s) de eOptics repetidos o de otro día'); end if;
  if n_auto >= 2 then r := r || jsonb_build_object('t', 'Fotos claras, un comprobante por foto',
     'x', 'Toma la foto derecha, con buena luz y que se vean el monto y la fecha completos.',
     'd', n_auto || ' foto(s) que el sistema no reconoció'); end if;
  if n_dep >= 2 then r := r || jsonb_build_object('t', 'Un ticket del depositador, una vez',
     'x', 'Sube cada ticket del depositador una sola vez; si el depositador imprime dos, sube solo uno.',
     'd', n_dep || ' ticket(s) de depósito repetidos'); end if;
  if n_tarde >= 2 then r := r || jsonb_build_object('t', 'Empieza tu corte 20 minutos antes',
     'x', 'Prepara los comprobantes antes de la hora de cierre para no pasarte del límite.',
     'd', n_tarde || ' cierre(s) tarde'); end if;
  if n_dest >= 2 then r := r || jsonb_build_object('t', 'Sube los pagos el mismo día',
     'x', 'Las transferencias y vouchers súbelos en el turno en que se cobran; los de otro día necesitan firma del Dr.',
     'd', n_dest || ' comprobante(s) de otro día'); end if;
  if n_fondo >= 1 then r := r || jsonb_build_object('t', 'Cuenta el fondo con calma al abrir',
     'x', 'El fondo con el que abres debe ser el mismo que dejó el cierre anterior.',
     'd', n_fondo || ' apertura(s) con fondo distinto'); end if;
  if jsonb_array_length(r) = 0 and n_turnos > 0 then r := jsonb_build_array(jsonb_build_object('t', '¡Vas muy bien!',
     'x', 'Sigue así: comprobantes completos y cierres a tiempo.', 'd', n_ok || ' de ' || n_turnos || ' turnos cuadrados en 4 semanas')); end if;
  return jsonb_build_object('turnos', n_turnos, 'cuadrados', n_ok, 'consejos', r);
end $$;

-- Dirección: ver la pantalla de inicio de un usuario tal como la ve (solo lectura; la sesión interna vence al instante)
create or replace function con_ver_como(p_token uuid, p_usuario uuid, p_mes date default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios; x con_usuarios; v_tmp uuid; r jsonb;
begin
  u := _con_sesion(p_token);
  perform _con_rol(u, 'admin');
  select * into x from con_usuarios where id = p_usuario;
  if not found then raise exception 'Usuario no encontrado.'; end if;
  if x.rol <> 'cajero' then raise exception 'La vista está disponible para cajeras.'; end if;
  insert into con_sesiones(usuario_id, expira) values (x.id, now() + interval '1 minute') returning token into v_tmp;
  r := jsonb_build_object('usuario', jsonb_build_object('id', x.id, 'nombre', x.nombre, 'activo', x.activo),
    'estado', con_estado(v_tmp), 'mi', con_mi_tablero(v_tmp), 'pend', con_mis_pendientes(v_tmp),
    'entregas', con_mis_entregas(v_tmp), 'calendario', con_mi_calendario(v_tmp, p_mes), 'sugerencias', con_mis_sugerencias(v_tmp));
  update con_sesiones set expira = now() - interval '1 second' where token = v_tmp;
  perform _con_log(u.id, 'ver_como', jsonb_build_object('usuario', x.id));
  return r;
end $$;

grant execute on function con_mi_calendario(uuid,date), con_recordar_firma(uuid,uuid), con_mis_sugerencias(uuid),
  con_ver_como(uuid,uuid,date) to anon, authenticated;
