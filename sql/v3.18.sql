-- v3.18 · Cierre manual sin depositador, entrega en persona, bitácora · Face ID · botón en Telegram

-- ===================== Face ID (llaves de acceso) =====================
create table if not exists con_passkeys (
  id text primary key,                 -- id de la credencial (base64url)
  usuario_id uuid not null references con_usuarios(id),
  public_key text not null,            -- base64url
  counter bigint not null default 0,
  transports text[],
  rp_id text not null,
  dispositivo text,
  creado timestamptz not null default now(),
  usado_en timestamptz
);
create table if not exists con_pk_retos (
  id uuid primary key default gen_random_uuid(),
  reto text not null,
  usuario_id uuid,
  tipo text not null,
  expira timestamptz not null default now() + interval '5 minutes'
);
alter table con_passkeys enable row level security;
alter table con_pk_retos enable row level security;

create or replace function _con_sesion_passkey(p_uid uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios; v_tok uuid;
begin
  select * into u from con_usuarios where id = p_uid and activo;
  if not found then return jsonb_build_object('ok', false, 'error', 'Usuario inactivo.'); end if;
  if coalesce(u.bloqueado, false) then return jsonb_build_object('ok', false, 'error', 'Usuario bloqueado.'); end if;
  delete from con_sesiones where expira < now();
  delete from con_pk_retos where expira < now();
  insert into con_sesiones(usuario_id, expira) values (u.id, now() + interval '15 minutes') returning token into v_tok;
  perform _con_log(u.id, 'login_faceid', null);
  return jsonb_build_object('ok', true, 'token', v_tok);
end $$;
revoke execute on function _con_sesion_passkey(uuid) from public, anon, authenticated;
grant execute on function _con_sesion_passkey(uuid) to service_role;

create or replace function con_mis_passkeys(p_token uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios;
begin
  u := _con_sesion(p_token);
  return coalesce((select jsonb_agg(jsonb_build_object('id', id, 'dispositivo', dispositivo, 'creado', creado, 'usado_en', usado_en) order by creado desc)
    from con_passkeys where usuario_id = u.id), '[]'::jsonb);
end $$;
grant execute on function con_mis_passkeys(uuid) to anon, authenticated;

-- ===================== Telegram con botón "Abrir en Caja COE" =====================
insert into con_config(clave, valor) values ('app_url', 'https://drvillegasta-beep.github.io/coe-conciliacion.html/coe-conciliacion.html')
on conflict (clave) do nothing;

create or replace function _con_telegram_url(p_texto text, p_html boolean, p_url text) returns bigint
language plpgsql security definer set search_path = public, extensions as $$
declare v_key text; v_req bigint;
begin
  if coalesce((select valor from con_config where clave = 'telegram_activo'), 'si') = 'no' then return null; end if;
  select valor into v_key from con_config where clave = 'webhook_key';
  select net.http_post(url := 'https://ckjkdenwqicdjvodflba.supabase.co/functions/v1/con-telegram',
    body := jsonb_build_object('texto', p_texto, 'html', p_html,
              'boton', case when p_url is not null then jsonb_build_object('texto', '🔓 Abrir en Caja COE (Face ID)', 'url', p_url) end),
    headers := jsonb_build_object('Content-Type','application/json','x-coe-key', coalesce(v_key,'')),
    timeout_milliseconds := 30000) into v_req;
  return v_req;
exception when others then return null;
end $$;

create or replace function _con_telegram(p_texto text, p_html boolean) returns bigint
language plpgsql security definer set search_path = public, extensions as $$
begin
  return _con_telegram_url(p_texto, p_html, (select valor from con_config where clave = 'app_url'));
end $$;
revoke execute on function _con_telegram_url(text,boolean,text) from public, anon, authenticated;

-- ===================== Cierre manual sin depositador =====================
create table if not exists con_entregas (
  id uuid primary key default gen_random_uuid(),
  folio int generated always as identity,
  turno_id uuid not null unique references con_turnos(id),
  caja_id uuid not null,
  fecha date not null,
  cajera_id uuid not null,
  motivo text not null,
  arqueo jsonb not null,
  monto_declarado numeric not null,
  foto text not null,
  creado timestamptz not null default now(),
  estado text not null default 'por_entregar' check (estado in ('por_entregar','entregado','depositado')),
  recibido_por uuid, recibido_en timestamptz, arqueo_recibido jsonb, monto_recibido numeric,
  diferencia numeric, nota text, deposito_foto text
);
alter table con_entregas enable row level security;
create table if not exists con_manual_permisos (
  usuario_id uuid not null, mes date not null, extra int not null default 0, primary key (usuario_id, mes)
);
alter table con_manual_permisos enable row level security;

update con_config set valor = valor || ',cierre_manual,entrega_recibida,manual_limite,entrega_depositada'
 where clave = 'push_tipos' and valor not like '%cierre_manual%';

create or replace function _con_alerta_prioritaria(p_tipo text) returns boolean
language sql immutable as $$
  select p_tipo in ('diferencia','aclaracion','fondo_apertura','turno_sin_cerrar','turno_sin_registro',
                    'cierre_automatico','cierre_pendiente','cierre_dia_tardio','ingreso_rechazado','cierre_manual','manual_limite')
$$;

-- Ajusta el turno si lo entregado/depositado no coincide con lo declarado
create or replace function _con_entrega_ajuste(p_entrega uuid, p_dif numeric, p_como text) returns void
language plpgsql security definer set search_path = public as $$
declare e con_entregas; t con_turnos; v_tol numeric; v_est text;
begin
  select * into e from con_entregas where id = p_entrega;
  select * into t from con_turnos where id = e.turno_id;
  select s.tolerancia into v_tol from con_cajas c join con_sucursales s on s.id = c.sucursal_id where c.id = e.caja_id;
  if abs(p_dif) <= coalesce(v_tol, 0) then return; end if;
  v_est := case when coalesce(t.dif_total,0) + p_dif < -v_tol then 'faltante' when coalesce(t.dif_total,0) + p_dif > v_tol then 'sobrante' else t.estado end;
  update con_turnos set dif_efectivo = coalesce(dif_efectivo,0) + p_dif, dif_total = coalesce(dif_total,0) + p_dif,
         estado = v_est, aclarado_en = null, revisado_en = null, revisado_por = null
   where id = t.id;
  perform _con_alerta('diferencia', t.id, _con_etiqueta(t.id) || ': cierre manual folio ' || e.folio || ' — declaró ' ||
    _con_m(e.monto_declarado) || ' y ' || p_como || ' ' || _con_m(e.monto_declarado + p_dif) || ' (' ||
    case when p_dif < 0 then 'FALTANTE ' || _con_m(abs(p_dif)) else 'sobrante ' || _con_m(p_dif) end || ').');
end $$;
revoke execute on function _con_entrega_ajuste(uuid,numeric,text) from public, anon, authenticated;

create or replace function con_cerrar_manual(p_token uuid, p_turno uuid, p_fondo_final jsonb, p_arqueo jsonb,
  p_motivo text, p_foto text, p_justificacion text, p_pin text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios; t con_turnos; v_modo text; v_tot numeric; v_usados int; v_extra int; v_mes date; r jsonb; v_e uuid; v_folio int;
begin
  u := _con_sesion(p_token);
  select * into t from con_turnos where id = p_turno;
  if not found then raise exception 'Turno no encontrado.'; end if;
  if t.usuario_id <> u.id then raise exception 'Solo quien abrió el turno puede cerrarlo.'; end if;
  if t.estado <> 'abierto' then raise exception 'Este turno ya está cerrado.'; end if;
  select modo_efectivo into v_modo from con_cajas where id = t.caja_id;
  if v_modo <> 'por_turno' then raise exception 'Esta caja no usa cierre manual.'; end if;
  if coalesce(trim(p_motivo),'') = '' then raise exception 'Elige el motivo del cierre manual.'; end if;
  if coalesce(p_foto,'') = '' or position(t.id::text in p_foto) <> 1 then raise exception 'Falta la foto del efectivo extendido.'; end if;
  perform _con_validar_conteo(p_arqueo);
  v_tot := _con_total(p_arqueo);
  if v_tot <= 0 then raise exception 'El arqueo está en cero: si no hay efectivo que entregar, cierra normal.'; end if;

  v_mes := date_trunc('month', t.fecha)::date;
  select count(*) into v_usados from con_entregas where cajera_id = u.id and date_trunc('month', fecha) = v_mes and turno_id <> t.id;
  select coalesce(extra, 0) into v_extra from con_manual_permisos where usuario_id = u.id and mes = v_mes;
  if v_usados >= 3 + coalesce(v_extra, 0) then
    if not exists (select 1 from con_alertas where tipo = 'manual_limite' and turno_id = t.id and revisado_en is null) then
      perform _con_alerta('manual_limite', t.id, _con_etiqueta(t.id) || ': ' || u.nombre || ' pide un cierre manual más (ya usó '
        || v_usados || ' este mes). Efectivo declarado ' || _con_m(v_tot) || '. Motivo: ' || trim(p_motivo) || '.');
    end if;
    return jsonb_build_object('ok', false, 'code', 'LIMITE',
      'error', 'Ya usaste tus ' || (3 + coalesce(v_extra,0)) || ' cierres manuales de este mes. Se le pidió autorización al Dr.; cuando la dé, vuelve a firmar.');
  end if;

  delete from con_entregas where turno_id = t.id and estado = 'por_entregar';
  insert into con_entregas(turno_id, caja_id, fecha, cajera_id, motivo, arqueo, monto_declarado, foto)
  values (t.id, t.caja_id, t.fecha, u.id, trim(p_motivo), p_arqueo, v_tot, p_foto) returning id, folio into v_e, v_folio;

  r := con_cerrar_turno(p_token, p_turno, p_fondo_final, p_justificacion, p_pin);
  if not coalesce((r->>'ok')::boolean, false) then
    delete from con_entregas where id = v_e;
    return r;
  end if;
  perform _con_alerta('cierre_manual', t.id, _con_etiqueta(t.id) || ': CIERRE MANUAL sin ticket del depositador · folio ' || v_folio ||
    '. Efectivo por entregar ' || _con_m(v_tot) || '. Motivo: ' || trim(p_motivo) || '. ' || u.nombre ||
    ' es responsable del efectivo hasta entregarlo al Director o a la Dra. (plazo 48 h).');
  perform _con_log(u.id, 'cierre_manual', jsonb_build_object('turno', t.id, 'entrega', v_e, 'monto', v_tot));
  return r || jsonb_build_object('folio', v_folio, 'manual', v_tot);
end $$;

create or replace function con_recibir_entrega(p_token uuid, p_entrega uuid, p_arqueo jsonb, p_pin_cajera text, p_pin text, p_nota text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare u con_usuarios; e con_entregas; v_err text; v_tot numeric; v_caj text;
begin
  u := _con_sesion(p_token);
  perform _con_rol(u, 'admin');
  select * into e from con_entregas where id = p_entrega for update;
  if not found then raise exception 'Entrega no encontrada.'; end if;
  if e.estado <> 'por_entregar' then raise exception 'Esa entrega ya se resolvió.'; end if;
  perform _con_validar_conteo(p_arqueo);
  v_tot := _con_total(p_arqueo);
  v_err := _con_pin(e.cajera_id, p_pin_cajera);
  if v_err is not null then return jsonb_build_object('ok', false, 'error', 'PIN de la cajera: ' || v_err); end if;
  v_err := _con_pin(u.id, p_pin);
  if v_err is not null then return jsonb_build_object('ok', false, 'error', 'Su PIN: ' || v_err); end if;
  update con_entregas set estado = 'entregado', recibido_por = u.id, recibido_en = now(), arqueo_recibido = p_arqueo,
         monto_recibido = v_tot, diferencia = v_tot - monto_declarado, nota = nullif(trim(p_nota),'')
   where id = e.id;
  select nombre into v_caj from con_usuarios where id = e.cajera_id;
  perform _con_alerta('entrega_recibida', e.turno_id, 'Folio ' || e.folio || ' · ' || _con_etiqueta(e.turno_id) ||
    E'\nEntregó: ' || v_caj || ' (PIN) · Recibió: ' || u.nombre || ' (PIN)' ||
    E'\n' || to_char(now() at time zone 'America/Mexico_City', 'DD/MM/YYYY HH24:MI') ||
    E'\nDeclarado ' || _con_m(e.monto_declarado) || ' · Recibido ' || _con_m(v_tot) ||
    case when v_tot = e.monto_declarado then ' · coincide' else ' · diferencia ' || _con_m(v_tot - e.monto_declarado) end ||
    coalesce(E'\nNota: ' || nullif(trim(p_nota),''), ''));
  perform _con_entrega_ajuste(e.id, v_tot - e.monto_declarado, 'se recibieron');
  perform _con_log(u.id, 'entrega_recibida', jsonb_build_object('entrega', e.id, 'monto', v_tot));
  return jsonb_build_object('ok', true, 'folio', e.folio, 'recibido', v_tot, 'diferencia', v_tot - e.monto_declarado);
end $$;

create or replace function con_entrega_depositar(p_token uuid, p_entrega uuid, p_foto text, p_monto numeric, p_pin text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare u con_usuarios; e con_entregas; v_err text;
begin
  u := _con_sesion(p_token);
  select * into e from con_entregas where id = p_entrega for update;
  if not found then raise exception 'Entrega no encontrada.'; end if;
  if e.cajera_id <> u.id and u.rol <> 'admin' then raise exception 'Solo la responsable puede registrar el depósito.'; end if;
  if e.estado <> 'por_entregar' then raise exception 'Esa entrega ya se resolvió.'; end if;
  if coalesce(p_foto,'') = '' then raise exception 'Sube la foto del ticket del depositador.'; end if;
  if coalesce(p_monto,0) <= 0 then raise exception 'Escribe el monto del ticket.'; end if;
  v_err := _con_pin(u.id, p_pin);
  if v_err is not null then return jsonb_build_object('ok', false, 'error', v_err); end if;
  update con_entregas set estado = 'depositado', deposito_foto = p_foto, monto_recibido = p_monto, recibido_en = now(),
         recibido_por = u.id, diferencia = p_monto - monto_declarado where id = e.id;
  perform _con_alerta('entrega_depositada', e.turno_id, 'Folio ' || e.folio || ' · ' || _con_etiqueta(e.turno_id) ||
    ': el efectivo del cierre manual se depositó después. Declarado ' || _con_m(e.monto_declarado) || ' · ticket ' || _con_m(p_monto) || '.');
  perform _con_entrega_ajuste(e.id, p_monto - e.monto_declarado, 'se depositaron');
  perform _con_log(u.id, 'entrega_depositada', jsonb_build_object('entrega', e.id, 'monto', p_monto));
  return jsonb_build_object('ok', true);
end $$;

create or replace function con_permitir_manual(p_token uuid, p_alerta uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios; a con_alertas; v_uid uuid;
begin
  u := _con_sesion(p_token);
  perform _con_rol(u, 'admin');
  select * into a from con_alertas where id = p_alerta and tipo = 'manual_limite';
  if not found then raise exception 'Solicitud no encontrada.'; end if;
  select usuario_id into v_uid from con_turnos where id = a.turno_id;
  insert into con_manual_permisos(usuario_id, mes, extra) values (v_uid, date_trunc('month', a.fecha)::date, 1)
  on conflict (usuario_id, mes) do update set extra = con_manual_permisos.extra + 1;
  update con_alertas set revisado_por = u.id, revisado_en = now() where id = a.id;
  perform _con_log(u.id, 'permitir_manual', jsonb_build_object('alerta', a.id, 'usuario', v_uid));
  return jsonb_build_object('ok', true);
end $$;

create or replace function _con_entrega_json(e con_entregas) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', e.id, 'folio', e.folio, 'turno_id', e.turno_id, 'fecha', e.fecha,
    'turno', (select turno from con_turnos where id = e.turno_id), 'caja', (select nombre from con_cajas where id = e.caja_id),
    'cajera', (select nombre from con_usuarios where id = e.cajera_id), 'motivo', e.motivo, 'arqueo', e.arqueo,
    'monto_declarado', e.monto_declarado, 'foto', e.foto, 'creado', e.creado, 'estado', e.estado,
    'recibido_por', (select nombre from con_usuarios where id = e.recibido_por), 'recibido_en', e.recibido_en,
    'monto_recibido', e.monto_recibido, 'diferencia', e.diferencia, 'nota', e.nota, 'deposito_foto', e.deposito_foto,
    'horas', round(extract(epoch from (coalesce(e.recibido_en, now()) - e.creado)) / 3600.0, 1),
    'vencida', e.estado = 'por_entregar' and now() - e.creado > interval '48 hours')
$$;
revoke execute on function _con_entrega_json(con_entregas) from public, anon, authenticated;

create or replace function con_entregas_lista(p_token uuid, p_mes date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios;
begin
  u := _con_sesion(p_token);
  perform _con_rol(u, 'admin', 'contabilidad');
  return coalesce((select jsonb_agg(_con_entrega_json(e) order by e.creado desc) from con_entregas e
     join con_cajas c on c.id = e.caja_id
    where (p_mes is null or date_trunc('month', e.fecha) = date_trunc('month', p_mes)) and _con_ve_sucursal(u, c.sucursal_id)), '[]'::jsonb);
end $$;

create or replace function con_entregas_pend(p_token uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios;
begin
  u := _con_sesion(p_token);
  perform _con_rol(u, 'admin', 'contabilidad');
  return jsonb_build_object(
    'entregas', coalesce((select jsonb_agg(_con_entrega_json(e) order by e.creado) from con_entregas e
       join con_cajas c on c.id = e.caja_id where e.estado = 'por_entregar' and _con_ve_sucursal(u, c.sucursal_id)), '[]'::jsonb),
    'solicitudes', coalesce((select jsonb_agg(jsonb_build_object('alerta', a.id, 'mensaje', a.mensaje, 'creada', a.creada) order by a.creada)
       from con_alertas a where a.tipo = 'manual_limite' and a.revisado_en is null and _con_ve_sucursal(u, a.sucursal_id)), '[]'::jsonb));
end $$;

create or replace function con_mis_entregas(p_token uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare u con_usuarios;
begin
  u := _con_sesion(p_token);
  return coalesce((select jsonb_agg(_con_entrega_json(e) order by e.creado) from con_entregas e
    where e.cajera_id = u.id and e.estado = 'por_entregar'), '[]'::jsonb);
end $$;

grant execute on function con_cerrar_manual(uuid,uuid,jsonb,jsonb,text,text,text,text), con_recibir_entrega(uuid,uuid,jsonb,text,text,text),
  con_entrega_depositar(uuid,uuid,text,numeric,text), con_permitir_manual(uuid,uuid), con_entregas_lista(uuid,date),
  con_entregas_pend(uuid), con_mis_entregas(uuid) to anon, authenticated;

-- Recordatorio diario (10:00 y 15:00) de efectivo por entregar, hasta resolverse
create or replace function _con_aviso_entregas() returns text
language plpgsql security definer set search_path = public as $$
declare v_n int; v_html text; v_txt text;
begin
  select count(*),
    string_agg(case when now() - e.creado > interval '48 hours' then '🔴 <b>VENCIDO</b> · ' else '• ' end ||
      'Folio ' || e.folio || ' · <b>' || to_char(e.fecha,'DD/MM') || ' ' || _con_tg_esc(c.nombre) || '</b> · <b>' || _con_m(e.monto_declarado) || '</b> · ' ||
      _con_tg_esc(initcap(uu.nombre)) || ' · ' || round(extract(epoch from now() - e.creado)/3600) || ' h', E'\n' order by e.creado),
    string_agg('Folio ' || e.folio || ' ' || c.nombre || ' ' || _con_m(e.monto_declarado) || ' · ' || initcap(uu.nombre), E'\n' order by e.creado)
    into v_n, v_html, v_txt
  from con_entregas e join con_cajas c on c.id = e.caja_id join con_usuarios uu on uu.id = e.cajera_id
  where e.estado = 'por_entregar';
  if coalesce(v_n,0) = 0 then return null; end if;
  perform _con_telegram('💵💵 <b>EFECTIVO POR ENTREGAR · ' || v_n || '</b> 💵💵' || E'\n\n' || v_html || E'\n\n' ||
    '👉 La responsable debe entregarlo al Director o a la Dra. (o depositarlo y subir el ticket). Plazo 48 h. Este aviso se repite hasta resolverlo.', true);
  perform fin__avisos_disparar(jsonb_build_object('momento', 'caja', 'directo',
    (select jsonb_agg(jsonb_build_object('usuario_id', u.id, 'title', '🔴 PRIORITARIA · ' || v_n || ' efectivo(s) por entregar',
        'body', left(v_txt, 400), 'tag', 'coe-caja-entregas-' || to_char(now(),'YYYYMMDDHH24'),
        'url', 'https://drvillegasta-beep.github.io/coe-conciliacion.html/coe-conciliacion.html'))
     from fin_usuarios u where u.rol = 'admin' and u.activo)));
  return v_txt;
exception when others then return null;
end $$;
revoke execute on function _con_aviso_entregas() from public, anon, authenticated;

-- ===================== Parches =====================
do $patch$
declare v text; a text;
begin
  -- Cierre: el efectivo declarado en cierre manual cuenta como depositado
  v := pg_get_functiondef('con_cerrar_turno(uuid,uuid,jsonb,text,text)'::regprocedure);
  if position('con_entregas' in v) = 0 then
    a := $s$  if pt > 0 and rv = 0 then$s$;
    if position(a in v) = 0 then raise exception 'm1'; end if;
    v := replace(v, a, $s$  rd := rd + coalesce((select sum(monto_declarado) from con_entregas where turno_id = any(v_ids)), 0);
$s$ || a);
    execute v;
  end if;

  -- Recordatorio de entregas junto con el escalamiento
  v := pg_get_functiondef('_con_aviso_pendientes()'::regprocedure);
  if position('_con_aviso_entregas' in v) = 0 then
    a := $s$begin
  v_fin := $s$;
    if position(a in v) = 0 then raise exception 'm2'; end if;
    v := replace(v, a, $s$begin
  perform _con_aviso_entregas();
  v_fin := $s$);
    execute v;
  end if;

  -- Mapa del mes: marca de cierre manual
  v := pg_get_functiondef('con_mapa_mes(uuid,date)'::regprocedure);
  if position('con_entregas' in v) = 0 then
    a := $s$'revisado', t.revisado_en is not null))$s$;
    if position(a in v) = 0 then raise exception 'm3'; end if;
    v := replace(v, a, $s$'revisado', t.revisado_en is not null, 'manual', (select e.estado from con_entregas e where e.turno_id = t.id)))$s$);
    execute v;
  end if;

  -- Revisión: datos para agrupar y depurar "Por resolver"
  v := pg_get_functiondef('con_revision_turnos(uuid,integer)'::regprocedure);
  if position('aclarado_en' in v) = 0 then
    a := $s$      'revisado_en', m.revisado_en, 'revisado_por', (select nombre from con_usuarios where id = m.revisado_por))
    order by$s$;
    if position(a in v) = 0 then raise exception 'm4'; end if;
    v := replace(v, a, $s$      'revisado_en', m.revisado_en, 'revisado_por', (select nombre from con_usuarios where id = m.revisado_por),
      'aclarado_en', m.aclarado_en, 'tarde', m.tarde, 'n_prio', cardinality(m.prio), 'n_mod', cardinality(m.mod),
      'manual', (select e.estado from con_entregas e where e.turno_id = m.id))
    order by$s$);
    execute v;
  end if;

  -- Telegram: formatos de cierre manual y botón con el turno
  v := pg_get_functiondef('_con_tg_alerta(con_alertas,text)'::regprocedure);
  if position('cierre_manual' in v) = 0 then
    a := $s$  elsif a.tipo = 'aclaracion_faltante' then$s$;
    if position(a in v) = 0 then raise exception 'm5'; end if;
    v := replace(v, a, $s$  elsif a.tipo = 'cierre_manual' then
    v_txt := '💵💵 <b>CIERRE MANUAL · EFECTIVO POR ENTREGAR</b> 💵💵' || E'\n' ||
             coalesce('<b>' || v_et || '</b>' || E'\n' || 'Responsable: <b>' || _con_tg_esc(coalesce(v_resp,'—')) || '</b>' || E'\n\n', '') ||
             _con_tg_esc(a.mensaje) || E'\n\n' || '👉 Lo reciben solo el Director o la Dra. en la app: Tablero → Efectivo por entregar.';
  elsif a.tipo = 'manual_limite' then
    v_txt := '🟠 <b>CIERRE MANUAL · LÍMITE DEL MES</b>' || E'\n' || _con_tg_esc(a.mensaje) || E'\n\n' || '👉 Autorícelo en el Tablero.';
  elsif a.tipo = 'entrega_recibida' then
    v_txt := '🧾 <b>COMPROBANTE DE ENTREGA DE EFECTIVO</b>' || E'\n' || _con_tg_esc(a.mensaje);
  elsif a.tipo = 'entrega_depositada' then
    v_txt := '🏦 <b>Cierre manual depositado</b>' || E'\n' || _con_tg_esc(a.mensaje);
$s$ || a);
    a := $s$  perform _con_telegram(v_txt, true);$s$;
    if position(a in v) = 0 then raise exception 'm6'; end if;
    v := replace(v, a, $s$  perform _con_telegram_url(v_txt, true, (select valor from con_config where clave = 'app_url') || coalesce('?turno=' || a.turno_id, ''));$s$);
    execute v;
  end if;
end $patch$;
