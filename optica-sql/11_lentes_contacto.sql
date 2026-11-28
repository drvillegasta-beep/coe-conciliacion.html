-- Migración opt_11_lentes_contacto (aplicada 2026-11-28)
-- 1) opt_examenes.lc jsonb: graduación de lentes de contacto {od:{esf,cil,eje,add,cb,dia,av},oi:{...},marca,reemplazo,dv}
-- 2) opt_expediente_guardar guarda examen.lc
-- 3) opt_trabajo_nuevo: en ventas de lente de contacto la hoja de laboratorio es opcional (la graduación viene del expediente)
alter table opt_examenes add column if not exists lc jsonb not null default '{}'::jsonb;
-- (ver definición completa de las funciones en la base; mismo cuerpo que 10_expediente.sql + campo lc y regla v_lc)
