-- ============================================================
-- MIGRACIÓN INCREMENTAL: Exclusiones de "Resto del mes pasado"
-- Ejecutar UNA vez en Supabase Dashboard > SQL Editor.
-- No recrea ni modifica tablas existentes; no borra datos.
--
-- Cuando el usuario elimina manualmente el ingreso automático
-- (source = 'month_closeover'), se registra una exclusión por
-- hogar + mes origen + mes destino. El arrastre automático la respeta;
-- solo el cierre manual (con confirmación) puede quitarla.
-- ============================================================

CREATE TABLE IF NOT EXISTS carryover_exclusions (
  id            UUID DEFAULT gen_random_uuid() PRIMARY KEY,
  household_id  UUID NOT NULL REFERENCES households(id) ON DELETE CASCADE,
  source_month  SMALLINT NOT NULL CHECK (source_month BETWEEN 1 AND 12),
  source_year   SMALLINT NOT NULL CHECK (source_year BETWEEN 2020 AND 2099),
  target_month  SMALLINT NOT NULL CHECK (target_month BETWEEN 1 AND 12),
  target_year   SMALLINT NOT NULL CHECK (target_year BETWEEN 2020 AND 2099),
  created_by    UUID REFERENCES auth.users(id) DEFAULT auth.uid(),
  created_at    TIMESTAMPTZ DEFAULT NOW(),
  CONSTRAINT carryover_exclusions_unique
    UNIQUE (household_id, source_month, source_year, target_month, target_year)
);

ALTER TABLE carryover_exclusions ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Hogar puede todo en carryover_exclusions" ON carryover_exclusions;
CREATE POLICY "Hogar puede todo en carryover_exclusions" ON carryover_exclusions
  USING (household_id = get_user_household_id())
  WITH CHECK (household_id = get_user_household_id());

-- Lock transaccional por hogar + mes destino: serializa crear / eliminar /
-- restaurar el arrastre entre ambos usuarios y dispositivos.
CREATE OR REPLACE FUNCTION carryover_lock(p_household UUID, p_target_month INT, p_target_year INT)
RETURNS VOID LANGUAGE sql AS $$
  SELECT pg_advisory_xact_lock(
    hashtextextended(p_household::text || ':carryover:' || p_target_month || ':' || p_target_year, 0)
  );
$$;

-- Creación automática atómica: no crea si hay exclusión o si ya existe
-- un "Resto del mes pasado" en el mes destino.
-- Devuelve 'created' | 'excluded' | 'exists'.
CREATE OR REPLACE FUNCTION carryover_try_auto_create(
  p_source_month INT, p_source_year INT,
  p_target_month INT, p_target_year INT,
  p_amount NUMERIC, p_notes TEXT
) RETURNS TEXT LANGUAGE plpgsql SECURITY INVOKER AS $$
DECLARE v_hh UUID := get_user_household_id();
BEGIN
  IF v_hh IS NULL THEN RAISE EXCEPTION 'Usuario sin hogar'; END IF;
  PERFORM carryover_lock(v_hh, p_target_month, p_target_year);

  IF EXISTS (SELECT 1 FROM carryover_exclusions
             WHERE household_id = v_hh
               AND source_month = p_source_month AND source_year = p_source_year
               AND target_month = p_target_month AND target_year = p_target_year) THEN
    RETURN 'excluded';
  END IF;

  IF EXISTS (SELECT 1 FROM incomes
             WHERE household_id = v_hh
               AND month = p_target_month AND year = p_target_year
               AND description = 'Resto del mes pasado') THEN
    RETURN 'exists';
  END IF;

  INSERT INTO incomes (household_id, month, year, description, amount, person,
                       income_date, notes, source, linked_month, linked_year, created_by)
  VALUES (v_hh, p_target_month, p_target_year, 'Resto del mes pasado', p_amount, 'Ambos',
          NULL, p_notes, 'month_closeover', p_source_month, p_source_year, auth.uid());
  RETURN 'created';
END;
$$;

-- Eliminación atómica del ingreso automático + registro de la exclusión.
-- Devuelve 'deleted' | 'not_found'.
CREATE OR REPLACE FUNCTION carryover_delete_income(p_income_id UUID)
RETURNS TEXT LANGUAGE plpgsql SECURITY INVOKER AS $$
DECLARE
  v_hh  UUID := get_user_household_id();
  v_row incomes%ROWTYPE;
  v_src_m INT; v_src_y INT;
BEGIN
  IF v_hh IS NULL THEN RAISE EXCEPTION 'Usuario sin hogar'; END IF;

  SELECT * INTO v_row FROM incomes WHERE id = p_income_id AND household_id = v_hh;
  IF NOT FOUND THEN RETURN 'not_found'; END IF;
  IF v_row.source IS DISTINCT FROM 'month_closeover' THEN
    RAISE EXCEPTION 'El ingreso no es un arrastre automático';
  END IF;

  PERFORM carryover_lock(v_hh, v_row.month, v_row.year);

  v_src_m := COALESCE(v_row.linked_month, CASE WHEN v_row.month = 1 THEN 12 ELSE v_row.month - 1 END);
  v_src_y := COALESCE(v_row.linked_year,  CASE WHEN v_row.month = 1 THEN v_row.year - 1 ELSE v_row.year END);

  INSERT INTO carryover_exclusions (household_id, source_month, source_year, target_month, target_year, created_by)
  VALUES (v_hh, v_src_m, v_src_y, v_row.month, v_row.year, auth.uid())
  ON CONFLICT ON CONSTRAINT carryover_exclusions_unique DO NOTHING;

  DELETE FROM incomes WHERE id = p_income_id AND household_id = v_hh;
  RETURN 'deleted';
END;
$$;

-- Quita la exclusión (solo la usa el cierre manual tras confirmación).
-- Devuelve TRUE si había una exclusión y se eliminó.
CREATE OR REPLACE FUNCTION carryover_clear_exclusion(
  p_source_month INT, p_source_year INT,
  p_target_month INT, p_target_year INT
) RETURNS BOOLEAN LANGUAGE plpgsql SECURITY INVOKER AS $$
DECLARE v_hh UUID := get_user_household_id(); v_n INT;
BEGIN
  IF v_hh IS NULL THEN RAISE EXCEPTION 'Usuario sin hogar'; END IF;
  PERFORM carryover_lock(v_hh, p_target_month, p_target_year);
  DELETE FROM carryover_exclusions
   WHERE household_id = v_hh
     AND source_month = p_source_month AND source_year = p_source_year
     AND target_month = p_target_month AND target_year = p_target_year;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n > 0;
END;
$$;

REVOKE EXECUTE ON FUNCTION carryover_try_auto_create(INT, INT, INT, INT, NUMERIC, TEXT) FROM anon;
REVOKE EXECUTE ON FUNCTION carryover_delete_income(UUID) FROM anon;
REVOKE EXECUTE ON FUNCTION carryover_clear_exclusion(INT, INT, INT, INT) FROM anon;
GRANT  EXECUTE ON FUNCTION carryover_try_auto_create(INT, INT, INT, INT, NUMERIC, TEXT) TO authenticated;
GRANT  EXECUTE ON FUNCTION carryover_delete_income(UUID) TO authenticated;
GRANT  EXECUTE ON FUNCTION carryover_clear_exclusion(INT, INT, INT, INT) TO authenticated;
