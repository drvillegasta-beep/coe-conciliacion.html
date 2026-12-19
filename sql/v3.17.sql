-- v3.17 · Corte único del día (un solo ticket de eOptics para 2 o 3 turnos)
-- 1) El turno de la mañana/comida que no se cierra pasa a PAUSA (no a "Sin cierre") a la hora
--    de cambio de turno, o la cajera lo pausa ella misma para abrir el siguiente.
-- 2) El último turno del día cierra con UN ticket: se concilian juntos todos los turnos en pausa
--    (o "sin cierre" del mismo día sin corte propio). Los incluidos quedan como 'agrupado'.
-- 3) Se pide autorización al Dr. (alerta corte_unico → Telegram/iPhone; Tablero → Autorizar).
-- 4) Si al final del día nadie hizo el corte único, la pausa pasa a "Sin cierre" (aviso grande).
-- 5) Días pasados: la cajera puede marcar un "Sin cierre" como corte único si la tarde ya cerró
--    con el ticket de todo el día.

alter table con_turnos add column if not exists corte_unico_id uuid references con_turnos(id);
alter table con_turnos add column if not exists corte_unico_aut_por uuid;
alter table con_turnos add column if not exists corte_unico_aut_en timestamptz;

do $c$ begin
  if not exists (select 1 from pg_constraint where conname = 'con_turnos_estado_check' and pg_get_constraintdef(oid) like '%agrupado%') then
    execute 'alter table con_turnos ' || 'drop constraint if exists con_turnos_estado_check';
    execute $q$alter table con_turnos add constraint con_turnos_estado_check check (estado = any (array['abierto','cuadrado','revisar','sobrante','faltante','sin_cierre','retro','pausa','agrupado']))$q$;
  end if;
end $c$;

update con_config set valor = valor || ',corte_unico,turno_en_pausa'
 where clave = 'push_tipos' and valor not like '%corte_unico%';

-- Turnos que entrarían al corte único de p_turno
create or replace function _con_grupo_unico(p_turno uuid) returns uuid[]
language sql stable security definer set search_path = public as $$
  select array_agg(g.id order by g.abierto_en)
    from con_turnos t join con_turnos g on g.caja_id = t.caja_id and g.fecha = t.fecha and g.id <> t.id
   where t.id = p_turno and g.abierto_en < t.abierto_en and g.estado in ('pausa','sin_cierre')
     and not exists (select 1 from con_evidencias e where e.turno_id = g.id and e.tipo = 'eoptics' and e.lectura_estado = 'ok')
$$;

create or replace function con_corte_unico_info(p_token uuid, p_turno uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios; v_g uuid[];
begin
  u := _con_sesion(p_token);
  v_g := _con_grupo_unico(p_turno);
  if v_g is null then return jsonb_build_object('turnos', '[]'::jsonb); end if;
  return jsonb_build_object(
    'turnos', (select jsonb_agg(jsonb_build_object('id', id, 'turno', turno, 'estado', estado) order by abierto_en) from con_turnos where id = any(v_g)),
    'fondo_inicial', (select fondo_inicial_total from con_turnos where id = v_g[1]),
    'rd', (select coalesce(sum((lectura->>'total')::numeric),0) from con_evidencias where turno_id = any(v_g) and tipo='depositador' and lectura_estado='ok'),
    'rv', (select coalesce(sum((lectura->>'total')::numeric),0) from con_evidencias where turno_id = any(v_g) and tipo='voucher' and lectura_estado='ok'),
    'rb', (select coalesce(sum((lectura->>'monto')::numeric),0) from con_evidencias where turno_id = any(v_g) and tipo='transferencia' and lectura_estado='ok'),
    'gastos', (select coalesce(sum(monto),0) from con_gastos where turno_id = any(v_g)));
end $$;

-- La cajera pausa su turno para abrir el siguiente (un solo corte al final del día)
create or replace function con_pausar_turno(p_token uuid, p_turno uuid, p_pin text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios; t con_turnos; v_err text;
begin
  u := _con_sesion(p_token);
  select * into t from con_turnos where id = p_turno for update;
  if not found then raise exception 'Turno no encontrado.'; end if;
  if t.usuario_id <> u.id and u.rol <> 'admin' then raise exception 'Solo quien abrió el turno puede pausarlo.'; end if;
  if t.estado <> 'abierto' then raise exception 'Este turno ya no está abierto.'; end if;
  if t.turno = 'vespertino' then raise exception 'El último turno del día no se pausa: ahí se hace el corte único.'; end if;
  if (select modo_efectivo from con_cajas where id = t.caja_id) = 'pagos' then raise exception 'La caja de pagos no usa corte único.'; end if;
  v_err := _con_pin(u.id, p_pin);
  if v_err is not null then return jsonb_build_object('ok', false, 'error', v_err); end if;
  update con_turnos set estado = 'pausa', responsable_id = coalesce(responsable_id, usuario_id),
    justificacion = 'En pausa desde las ' || to_char(now() at time zone 'America/Mexico_City','HH24:MI') || ': un solo corte al final del día (corte único).'
   where id = t.id;
  perform _con_alerta('turno_en_pausa', t.id, _con_etiqueta(t.id) || ': en pausa por ' || u.nombre || '. Se concilia con el corte único del último turno.');
  perform _con_log(u.id, 'pausar_turno', jsonb_build_object('turno', t.id));
  return jsonb_build_object('ok', true);
end $$;

-- Día pasado: el "Sin cierre" de la mañana se cubrió con el ticket de todo el día de la tarde
create or replace function con_unir_corte_unico(p_token uuid, p_turno uuid, p_pin text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios; t con_turnos; p con_turnos; v_err text;
begin
  u := _con_sesion(p_token);
  select * into t from con_turnos where id = p_turno for update;
  if not found then raise exception 'Turno no encontrado.'; end if;
  if t.usuario_id <> u.id and coalesce(t.responsable_id, t.usuario_id) <> u.id and u.rol not in ('admin','contabilidad') then
    raise exception 'Solo la responsable o la Dirección pueden hacerlo.'; end if;
  if t.estado not in ('sin_cierre','pausa') then raise exception 'Solo aplica a turnos sin cierre o en pausa.'; end if;
  if exists (select 1 from con_evidencias e where e.turno_id = t.id and e.tipo = 'eoptics' and e.lectura_estado = 'ok') then
    raise exception 'Este turno tiene su propio corte de eOptics: complétalo normal.'; end if;
  select * into p from con_turnos g
   where g.caja_id = t.caja_id and g.fecha = t.fecha and g.abierto_en > t.abierto_en
     and g.estado in ('cuadrado','faltante','sobrante','revisar')
     and exists (select 1 from con_evidencias e where e.turno_id = g.id and e.tipo = 'eoptics' and e.lectura_estado = 'ok')
   order by g.abierto_en desc limit 1;
  if not found then raise exception 'Ese día no hay un turno posterior de la misma caja cerrado con corte de eOptics. Completa el corte normal.'; end if;
  v_err := _con_pin(u.id, p_pin);
  if v_err is not null then return jsonb_build_object('ok', false, 'error', v_err); end if;
  update con_turnos set estado = 'agrupado', corte_unico_id = p.id, cerrado_en = coalesce(cerrado_en, now()),
    dif_efectivo = 0, dif_tarjeta = 0, dif_transferencia = 0, dif_total = 0,
    aclaracion = coalesce(aclaracion, 'Corte único: el ticket de eOptics del turno ' || p.turno || ' cubrió todo el día.'),
    aclarado_en = coalesce(aclarado_en, now())
   where id = t.id;
  update con_turnos set corte_unico_id = p.id, corte_unico_aut_por = null, corte_unico_aut_en = null where id = p.id;
  perform _con_alerta('corte_unico', p.id, _con_etiqueta(p.id) || ': corte único (marcado después por ' || u.nombre ||
    '). El ticket de eOptics de este turno cubrió también el ' || t.turno || ' (' || to_char(t.fecha,'DD/MM') ||
    '). Resultado del día: ' || case p.estado when 'cuadrado' then 'cuadró' when 'faltante' then 'FALTANTE ' || _con_m(abs(p.dif_total)) else p.estado end ||
    '. Requiere autorización del Dr.');
  perform _con_log(u.id, 'unir_corte_unico', jsonb_build_object('turno', t.id, 'principal', p.id));
  return jsonb_build_object('ok', true, 'principal', p.id);
end $$;

-- El Dr. autoriza
create or replace function con_autorizar_corte_unico(p_token uuid, p_turno uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios;
begin
  u := _con_sesion(p_token);
  perform _con_rol(u, 'admin');
  update con_turnos set corte_unico_aut_por = u.id, corte_unico_aut_en = now()
   where id = p_turno and corte_unico_id = id;
  if not found then raise exception 'Ese turno no tiene corte único.'; end if;
  update con_alertas set revisado_por = u.id, revisado_en = now()
   where turno_id = p_turno and tipo = 'corte_unico' and revisado_en is null;
  perform _con_log(u.id, 'autorizar_corte_unico', jsonb_build_object('turno', p_turno));
  return jsonb_build_object('ok', true);
end $$;

create or replace function con_cortes_unicos_pend(p_token uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios;
begin
  u := _con_sesion(p_token);
  perform _con_rol(u, 'admin', 'contabilidad');
  return coalesce((select jsonb_agg(jsonb_build_object(
      'id', p.id, 'fecha', p.fecha, 'turno', p.turno, 'caja', c.nombre, 'estado', p.estado, 'dif_total', p.dif_total,
      'responsable', (select nombre from con_usuarios where id = p.usuario_id),
      'incluye', (select jsonb_agg(g.turno order by g.abierto_en) from con_turnos g where g.corte_unico_id = p.id and g.id <> p.id))
      order by p.fecha desc, p.abierto_en desc)
    from con_turnos p join con_cajas c on c.id = p.caja_id
   where p.corte_unico_id = p.id and p.corte_unico_aut_en is null and _con_ve_sucursal(u, c.sucursal_id)), '[]'::jsonb);
end $$;

grant execute on function con_corte_unico_info(uuid,uuid), con_pausar_turno(uuid,uuid,text), con_unir_corte_unico(uuid,uuid,text),
  con_autorizar_corte_unico(uuid,uuid), con_cortes_unicos_pend(uuid) to anon, authenticated;
revoke execute on function _con_grupo_unico(uuid) from public, anon, authenticated;

-- ===== Parches a funciones existentes =====
do $patch$
declare v text; a text; b text;
begin
  ------------------------------------------------------------------ con_cerrar_turno
  v := pg_get_functiondef('con_cerrar_turno(uuid,uuid,jsonb,text,text)'::regprocedure);
  if position('v_grupo' in v) = 0 then
    a := 'nom jsonb := ';
    if position(a in v) = 0 then raise exception 'p1'; end if;
    v := replace(v, a, 'v_grupo uuid[]; v_ids uuid[]; v_fi numeric; v_lista text;' || E'\n  ' || a);

    a := $s$if eo is null then raise exception 'Falta el corte de eOptics de tu turno.'; end if;$s$;
    if position(a in v) = 0 then raise exception 'p2'; end if;
    v := replace(v, a, a || $s$
  -- Corte único: un solo ticket cubre los turnos en pausa (o sin cierre) del mismo día
  v_grupo := _con_grupo_unico(t.id);
  v_ids := array[t.id] || coalesce(v_grupo, '{}'::uuid[]);
  v_fi := coalesce((select fondo_inicial_total from con_turnos where id = v_grupo[1]), t.fondo_inicial_total);$s$);

    a := $s$    where turno_id = t.id and tipo = 'depositador' and lectura_estado = 'ok';$s$;
    if position(a in v) = 0 then raise exception 'p3'; end if;
    v := replace(v, a, $s$    where turno_id = any(v_ids) and tipo = 'depositador' and lectura_estado = 'ok';$s$);
    a := $s$    where turno_id = t.id and tipo = 'voucher' and lectura_estado = 'ok';$s$;
    if position(a in v) = 0 then raise exception 'p4'; end if;
    v := replace(v, a, $s$    where turno_id = any(v_ids) and tipo = 'voucher' and lectura_estado = 'ok';$s$);
    a := $s$    where turno_id = t.id and tipo = 'transferencia' and lectura_estado = 'ok';$s$;
    if position(a in v) = 0 then raise exception 'p5'; end if;
    v := replace(v, a, $s$    where turno_id = any(v_ids) and tipo = 'transferencia' and lectura_estado = 'ok';$s$);
    a := $s$v_g  := coalesce((select sum(monto) from con_gastos where turno_id = t.id), 0);$s$;
    if position(a in v) = 0 then raise exception 'p6'; end if;
    v := replace(v, a, $s$v_g  := coalesce((select sum(monto) from con_gastos where turno_id = any(v_ids)), 0);$s$);
    a := $s$de   := (rd + v_ff + v_g) - (t.fondo_inicial_total + pe);$s$;
    if position(a in v) = 0 then raise exception 'p7'; end if;
    v := replace(v, a, $s$de   := (rd + v_ff + v_g) - (v_fi + pe);$s$);

    a := $s$  perform _con_log(u.id, 'cerrar_turno', jsonb_build_object('turno', t.id, 'estado', v_estado, 'dif_total', dtot));
  return jsonb_build_object('ok', true, 'estado', v_estado, 'dif_total', dtot,$s$;
    if position(a in v) = 0 then raise exception 'p8'; end if;
    v := replace(v, a, $s$  if v_grupo is not null then
    select string_agg(initcap(turno), ', ' order by abierto_en) into v_lista from con_turnos where id = any(v_grupo);
    update con_turnos set estado = 'agrupado', corte_unico_id = t.id, cerrado_en = coalesce(cerrado_en, now()),
      dif_efectivo = 0, dif_tarjeta = 0, dif_transferencia = 0, dif_total = 0,
      aclaracion = coalesce(aclaracion, 'Corte único con el turno ' || t.turno || '.'), aclarado_en = coalesce(aclarado_en, now())
     where id = any(v_grupo);
    update con_turnos set corte_unico_id = t.id where id = t.id;
    perform _con_alerta('corte_unico', t.id, _con_etiqueta(t.id) || ': CORTE ÚNICO — un solo ticket de eOptics cubrió '
      || (array_length(v_grupo,1) + 1) || ' turnos (' || v_lista || ' + ' || initcap(t.turno) || '). Resultado: '
      || case v_estado when 'cuadrado' then 'cuadró' when 'faltante' then 'FALTANTE ' || _con_m(abs(dtot))
                       when 'sobrante' then 'sobrante ' || _con_m(dtot) else 'revisar' end
      || '. Requiere autorización del Dr.');
  end if;
  perform _con_log(u.id, 'cerrar_turno', jsonb_build_object('turno', t.id, 'estado', v_estado, 'dif_total', dtot, 'corte_unico', v_grupo));
  return jsonb_build_object('ok', true, 'estado', v_estado, 'dif_total', dtot, 'corte_unico', v_lista,$s$);
    execute v;
  end if;

  ------------------------------------------------------------------ con_revisar_candado
  v := pg_get_functiondef('con_revisar_candado()'::regprocedure);
  if position('turno_en_pausa' in v) = 0 then
    -- sin aviso "turno sin cerrar" para mañana/comida de hoy: van a pausa
    a := $s$        and (tt.fecha < v_hoy or v_local::time >= v_limite)
    loop$s$;
    if position(a in v) = 0 then raise exception 'c1'; end if;
    v := replace(v, a, $s$        and (tt.fecha < v_hoy or v_local::time >= v_limite)
        and not (tt.fecha = v_hoy and tt.turno in ('matutino','comida') and cc.modo_efectivo <> 'pagos')
    loop$s$);
    a := $s$      select tt.id from con_turnos tt join con_cajas cc on cc.id = tt.caja_id
      where cc.sucursal_id = r.sucursal_id and tt.estado = 'abierto'
        and (tt.turno = r.turno or (r.turno = 'vespertino' and tt.turno = 'comida')) and cc.modo_efectivo <> 'pagos'
        and (tt.fecha < v_hoy or v_local::time >= v_auto)
    loop
$s$;
    if position(a in v) = 0 then raise exception 'c2'; end if;
    v := replace(v, a, $s$      select tt.id, tt.turno, tt.fecha from con_turnos tt join con_cajas cc on cc.id = tt.caja_id
      where cc.sucursal_id = r.sucursal_id and tt.estado = 'abierto'
        and (tt.turno = r.turno or (r.turno = 'vespertino' and tt.turno = 'comida')) and cc.modo_efectivo <> 'pagos'
        and (tt.fecha < v_hoy or v_local::time >= v_auto)
    loop
      -- Mañana/comida de hoy: queda EN PAUSA hasta el corte único del último turno
      if t.fecha = v_hoy and t.turno in ('matutino','comida') and not (r.turno = 'vespertino' and t.turno = 'comida') then
        update con_turnos set estado = 'pausa', responsable_id = coalesce(responsable_id, usuario_id),
          justificacion = 'En pausa desde las ' || to_char(v_local, 'HH24:MI') || ' (cambio de turno): se espera un solo corte al final del día (corte único).'
         where id = t.id;
        perform _con_alerta('turno_en_pausa', t.id, _con_etiqueta(t.id) ||
          ': quedó EN PAUSA a las ' || to_char(v_local, 'HH24:MI') || ' (cambio de turno). Se concilia con el corte único del último turno.');
        n := n + 1;
        continue;
      end if;
$s$);
    a := $s$    if position(extract(isodow from v_local)::int::text in v_dias) > 0 and v_local::time >= v_limite then$s$;
    if position(a in v) = 0 then raise exception 'c3'; end if;
    v := replace(v, a, $s$    -- Pausas sin corte único al final del día (o de días anteriores) → Sin cierre
    for t in
      select tt.id from con_turnos tt join con_cajas cc on cc.id = tt.caja_id
      where cc.sucursal_id = r.sucursal_id and tt.estado = 'pausa'
        and (tt.fecha < v_hoy or (r.turno = 'vespertino' and v_local::time >= v_auto))
    loop
      update con_turnos set estado = 'sin_cierre', cerrado_en = now(),
        gastos_total = coalesce((select sum(monto) from con_gastos where turno_id = t.id), 0),
        justificacion = 'Quedó en pausa y no se hizo el corte único del día. Cerrado por el sistema a las ' || to_char(v_local, 'HH24:MI') || '.'
      where id = t.id;
      perform _con_alerta('cierre_automatico', t.id,
        _con_etiqueta(t.id) || ': quedó en pausa y no se hizo el corte único del día; el sistema lo cerró como "Sin cierre".');
      perform _con_log(null, 'cierre_automatico', jsonb_build_object('turno', t.id, 'pausa', true));
      n := n + 1;
    end loop;

$s$ || a);
    execute v;
  end if;

  ------------------------------------------------------------------ cierre del día: la pausa bloquea
  foreach b in array array['con_dia_cerrar_f(uuid,uuid,text,text,date)', 'con_dia_cerrar(uuid,uuid,text,text)'] loop
    begin
      v := pg_get_functiondef(b::regprocedure);
    exception when others then continue;
    end;
    a := $s$t.estado = 'sin_cierre' and c.modo_efectivo <> 'pagos'$s$;
    if position(a in v) > 0 then
      v := replace(v, a, $s$t.estado in ('sin_cierre','pausa') and c.modo_efectivo <> 'pagos'$s$);
      v := replace(v, $s$Hay turnos "Sin cierre": %.$s$, $s$Hay turnos "Sin cierre" o en pausa: %.$s$);
      execute v;
    end if;
  end loop;

  ------------------------------------------------------------------ abrir turno: la pausa no cuenta como último cierre
  v := pg_get_functiondef('con_abrir_turno(uuid,uuid,text,jsonb,text,text)'::regprocedure);
  a := $s$estado not in ('abierto','retro') and not retroactivo$s$;
  if position(a in v) > 0 then
    v := replace(v, a, $s$estado not in ('abierto','retro','pausa','agrupado') and not retroactivo$s$);
    execute v;
  end if;

  ------------------------------------------------------------------ resumen 19:00
  v := pg_get_functiondef('_con_aviso_cierre_dia()'::regprocedure);
  a := $s$filter (where t.estado not in ('cuadrado'))$s$;
  if position(a in v) > 0 then
    v := replace(v, a, $s$filter (where t.estado not in ('cuadrado','agrupado'))$s$);
    v := replace(v, $s$when 'abierto' then 'ABIERTO' else t.estado end$s$,
                    $s$when 'abierto' then 'ABIERTO' when 'agrupado' then 'en corte único' when 'pausa' then 'EN PAUSA' else t.estado end$s$);
    execute v;
  end if;

  ------------------------------------------------------------------ Telegram
  v := pg_get_functiondef('_con_tg_alerta(con_alertas,text)'::regprocedure);
  a := $s$  elsif a.tipo = 'aclaracion_faltante' then$s$;
  if position('corte_unico' in v) = 0 then
    if position(a in v) = 0 then raise exception 't1'; end if;
    v := replace(v, a, $s$  elsif a.tipo = 'corte_unico' then
    v_txt := '🟡 <b>CORTE ÚNICO · autorización del Dr.</b>' || E'\n' ||
             coalesce('<b>' || v_et || '</b> · ' || _con_tg_esc(coalesce(v_resp,'—')) || E'\n', '') ||
             _con_tg_esc(a.mensaje) || E'\n\n' || '👉 Autorícelo en el Tablero.';
  elsif a.tipo = 'turno_en_pausa' then
    v_txt := '⏸ ' || _con_tg_esc(a.mensaje);
$s$ || a);
    execute v;
  end if;
end $patch$;
