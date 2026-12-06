CREATE OR REPLACE FUNCTION public.can_operate() RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $$
  SELECT public.current_company_is_active() AND EXISTS (
    SELECT 1 FROM public.user_roles WHERE user_id = auth.uid() AND company_id = public.current_company_id() AND role IN ('admin','manager','staff'));
$$;

DROP POLICY IF EXISTS "user_roles admin manage" ON public.user_roles;
CREATE POLICY "user_roles admin manage" ON public.user_roles FOR ALL TO authenticated
USING (company_id = public.current_company_id() AND (public.has_role(auth.uid(),'admin') OR public.is_company_admin()))
WITH CHECK (company_id = public.current_company_id() AND (public.has_role(auth.uid(),'admin') OR public.is_company_admin())
  AND EXISTS (SELECT 1 FROM public.users u WHERE u.id = user_roles.user_id AND u.company_id = public.current_company_id()));

CREATE OR REPLACE FUNCTION public.validate_sale_item() RETURNS trigger LANGUAGE plpgsql SET search_path TO 'public' AS $$
DECLARE p record; priv boolean;
BEGIN
  IF NEW.quantity IS NULL OR NEW.quantity <= 0 THEN RAISE EXCEPTION 'Cantidad inválida'; END IF;
  IF NEW.unit_price IS NULL OR NEW.unit_price < 0 THEN RAISE EXCEPTION 'Precio inválido'; END IF;
  priv := current_user NOT IN ('authenticated','anon') OR public.has_role(auth.uid(),'admin') OR public.has_role(auth.uid(),'manager');
  IF NOT priv THEN
    IF NEW.product_id IS NULL THEN
      RAISE EXCEPTION 'Solo administradores o gerentes pueden cargar ítems sin producto' USING ERRCODE = 'P0001';
    END IF;
    SELECT price, price_retail, price_wholesale INTO p FROM public.products WHERE id = NEW.product_id AND company_id = NEW.company_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Producto inválido'; END IF;
    IF NOT (NEW.unit_price IN (coalesce(p.price,-1), coalesce(p.price_retail,-1), coalesce(p.price_wholesale,-1))
            OR (p.price IS NULL AND p.price_retail IS NULL AND p.price_wholesale IS NULL)) THEN
      RAISE EXCEPTION 'Solo administradores o gerentes pueden modificar el precio de lista';
    END IF;
  END IF;
  NEW.subtotal := round(NEW.quantity * NEW.unit_price, 2);
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION public.derive_sale_total() RETURNS trigger LANGUAGE plpgsql SET search_path TO 'public' AS $$
DECLARE sub numeric;
BEGIN
  NEW.discount := GREATEST(COALESCE(NEW.discount, 0), 0);
  NEW.tax := GREATEST(COALESCE(NEW.tax, 0), 0);
  IF TG_OP = 'INSERT' AND current_setting('app.pos_sale_total', true) = 'server' THEN RETURN NEW; END IF;
  SELECT COALESCE(SUM(subtotal), 0) INTO sub FROM public.sale_items WHERE sale_id = NEW.id;
  NEW.discount := LEAST(NEW.discount, sub);
  NEW.total := round(sub - NEW.discount + NEW.tax, 2);
  RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION public.guard_product_stock() RETURNS trigger LANGUAGE plpgsql SET search_path TO 'public' AS $$
BEGIN
  IF current_user IN ('authenticated','anon')
     AND NOT (public.has_role(auth.uid(),'admin') OR public.has_role(auth.uid(),'manager')) THEN
    IF NEW.current_stock IS DISTINCT FROM OLD.current_stock THEN
      RAISE EXCEPTION 'Solo administradores o gerentes pueden ajustar el stock directamente. Registrá un movimiento.' USING ERRCODE = 'P0001';
    END IF;
    IF NEW.price IS DISTINCT FROM OLD.price OR NEW.price_retail IS DISTINCT FROM OLD.price_retail
       OR NEW.price_wholesale IS DISTINCT FROM OLD.price_wholesale THEN
      RAISE EXCEPTION 'Solo administradores o gerentes pueden cambiar precios.' USING ERRCODE = 'P0001';
    END IF;
  END IF;
  RETURN NEW;
END $$;

DROP POLICY IF EXISTS sph_select ON public.supplier_price_history;
CREATE POLICY sph_select ON public.supplier_price_history FOR SELECT TO authenticated
USING (company_id = public.current_company_id() AND public.current_company_is_active());

DROP POLICY IF EXISTS "supplier_products company access" ON public.supplier_products;
CREATE POLICY "supplier_products company access" ON public.supplier_products FOR ALL TO authenticated
USING (company_id = public.current_company_id() AND public.current_company_is_active())
WITH CHECK (company_id = public.current_company_id() AND public.current_company_is_active());

DROP POLICY IF EXISTS "journal_entries company access" ON public.journal_entries;
CREATE POLICY "journal_entries company access" ON public.journal_entries FOR ALL TO authenticated
USING (company_id = public.current_company_id() AND public.current_company_is_active())
WITH CHECK (company_id = public.current_company_id() AND public.current_company_is_active());

DROP POLICY IF EXISTS "journal_lines company access" ON public.journal_lines;
CREATE POLICY "journal_lines company access" ON public.journal_lines FOR ALL TO authenticated
USING (company_id = public.current_company_id() AND public.current_company_is_active())
WITH CHECK (company_id = public.current_company_id() AND public.current_company_is_active());