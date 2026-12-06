
-- Fiscal invoices: require active subscription
DROP POLICY IF EXISTS "fiscal_invoices read own" ON public.fiscal_invoices;
CREATE POLICY "fiscal_invoices read own" ON public.fiscal_invoices FOR SELECT TO authenticated
  USING (company_id = public.current_company_id() AND public.current_company_is_active());
DROP POLICY IF EXISTS "fiscal_invoices draft insert" ON public.fiscal_invoices;
CREATE POLICY "fiscal_invoices draft insert" ON public.fiscal_invoices FOR INSERT TO authenticated
  WITH CHECK (company_id = public.current_company_id() AND public.current_company_is_active() AND public.can_manage_fiscal() AND status = 'draft' AND number IS NULL AND cae IS NULL);
DROP POLICY IF EXISTS "fiscal_invoices draft update" ON public.fiscal_invoices;
CREATE POLICY "fiscal_invoices draft update" ON public.fiscal_invoices FOR UPDATE TO authenticated
  USING (company_id = public.current_company_id() AND public.current_company_is_active() AND public.can_manage_fiscal() AND status = 'draft')
  WITH CHECK (company_id = public.current_company_id() AND status = 'draft' AND number IS NULL AND cae IS NULL);

-- touch_sale_total: bind to company
CREATE OR REPLACE FUNCTION public.touch_sale_total()
 RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $$
DECLARE r record;
BEGIN
  IF current_setting('app.pos_sale_total', true) = 'server' THEN RETURN NULL; END IF;
  IF TG_OP = 'DELETE' THEN r := OLD; ELSE r := NEW; END IF;
  UPDATE public.sales SET updated_at = now() WHERE id = r.sale_id AND company_id = r.company_id;
  RETURN NULL;
END $$;

-- sale_items: block direct changes on POS or annulled sales, and cross-company sale ids
CREATE OR REPLACE FUNCTION public.guard_sale_items()
 RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $$
DECLARE r record; s record;
BEGIN
  IF current_user NOT IN ('authenticated','anon') THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF; RETURN NEW;
  END IF;
  FOR r IN SELECT * FROM (SELECT OLD.sale_id AS sid, OLD.company_id AS cid WHERE TG_OP <> 'INSERT'
                          UNION ALL SELECT NEW.sale_id, NEW.company_id WHERE TG_OP <> 'DELETE') x LOOP
    SELECT source, status, company_id INTO s FROM public.sales WHERE id = r.sid;
    IF NOT FOUND OR s.company_id <> r.cid THEN RAISE EXCEPTION 'Venta inválida' USING ERRCODE = 'P0001'; END IF;
    IF s.source = 'pos' OR s.status = 'anulada' THEN
      RAISE EXCEPTION 'Los productos de esta venta no se pueden modificar' USING ERRCODE = 'P0001';
    END IF;
  END LOOP;
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF; RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_guard_sale_items ON public.sale_items;
CREATE TRIGGER trg_guard_sale_items BEFORE INSERT OR UPDATE OR DELETE ON public.sale_items
  FOR EACH ROW EXECUTE FUNCTION public.guard_sale_items();

-- sales: annulled sales cannot be reopened; source cannot change
CREATE OR REPLACE FUNCTION public.guard_sale_status()
 RETURNS trigger LANGUAGE plpgsql SET search_path TO 'public'
AS $$
BEGIN
  IF current_user IN ('authenticated','anon') THEN
    IF OLD.status = 'anulada' AND NEW.status IS DISTINCT FROM 'anulada' THEN
      RAISE EXCEPTION 'Una venta anulada no se puede reactivar' USING ERRCODE = 'P0001';
    END IF;
    IF NEW.source IS DISTINCT FROM OLD.source THEN
      RAISE EXCEPTION 'No se puede cambiar el origen de la venta' USING ERRCODE = 'P0001';
    END IF;
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_guard_sale_status ON public.sales;
CREATE TRIGGER trg_guard_sale_status BEFORE UPDATE ON public.sales
  FOR EACH ROW EXECUTE FUNCTION public.guard_sale_status();

-- annul_sale: only POS sales (stock was deducted by create_pos_sale)
CREATE OR REPLACE FUNCTION public.annul_sale(p_sale_id uuid)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $$
DECLARE cid uuid := public.current_company_id(); s record; it record;
BEGIN
  IF auth.uid() IS NULL OR cid IS NULL OR NOT public.can_operate() THEN
    RAISE EXCEPTION 'No autorizado' USING ERRCODE = '42501';
  END IF;
  SELECT id, status, source INTO s FROM public.sales WHERE id = p_sale_id AND company_id = cid FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Venta no encontrada'; END IF;
  IF s.status = 'anulada' THEN RETURN jsonb_build_object('id', s.id, 'duplicate', true); END IF;
  IF s.source <> 'pos' THEN RAISE EXCEPTION 'Solo se pueden anular ventas de caja' USING ERRCODE = 'P0001'; END IF;
  FOR it IN SELECT product_id, quantity FROM public.sale_items
            WHERE sale_id = p_sale_id AND company_id = cid AND product_id IS NOT NULL ORDER BY product_id LOOP
    UPDATE public.products SET current_stock = current_stock + it.quantity::integer
      WHERE id = it.product_id AND company_id = cid;
    INSERT INTO public.stock_movements (company_id, product_id, user_id, type, quantity, reason, movement_date)
    VALUES (cid, it.product_id, auth.uid(), 'entrada', it.quantity::integer, 'Anulación de venta POS', now());
  END LOOP;
  UPDATE public.sales SET status = 'anulada' WHERE id = p_sale_id;
  RETURN jsonb_build_object('id', s.id, 'duplicate', false);
END $$;

-- products: only admins/managers may set stock directly
CREATE OR REPLACE FUNCTION public.guard_product_stock()
 RETURNS trigger LANGUAGE plpgsql SET search_path TO 'public'
AS $$
BEGIN
  IF current_user IN ('authenticated','anon') AND NEW.current_stock IS DISTINCT FROM OLD.current_stock
     AND NOT (public.has_role(auth.uid(),'admin') OR public.has_role(auth.uid(),'manager')) THEN
    RAISE EXCEPTION 'Solo administradores o gerentes pueden ajustar el stock directamente. Registrá un movimiento.' USING ERRCODE = 'P0001';
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_guard_product_stock ON public.products;
CREATE TRIGGER trg_guard_product_stock BEFORE UPDATE ON public.products
  FOR EACH ROW EXECUTE FUNCTION public.guard_product_stock();

-- apply_stock_movement: duplicate branch bound to company
CREATE OR REPLACE FUNCTION public.apply_stock_movement(p_op_id uuid, p_product_id uuid, p_type text, p_quantity integer, p_reason text DEFAULT NULL::text, p_sale_type text DEFAULT NULL::text, p_logistics text DEFAULT NULL::text, p_movement_date timestamp with time zone DEFAULT now(), p_allow_negative boolean DEFAULT false)
 RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $$
DECLARE cid uuid := public.current_company_id(); prod record; new_stock integer; existing record;
BEGIN
  IF auth.uid() IS NULL OR cid IS NULL OR NOT public.can_operate() THEN
    RAISE EXCEPTION 'No autorizado' USING ERRCODE = '42501';
  END IF;
  IF p_op_id IS NOT NULL THEN
    SELECT id, product_id INTO existing FROM public.stock_movements WHERE client_op_id = p_op_id AND company_id = cid;
    IF FOUND THEN
      SELECT current_stock INTO new_stock FROM public.products WHERE id = existing.product_id AND company_id = cid;
      RETURN jsonb_build_object('movement_id', existing.id, 'stock', new_stock, 'duplicate', true);
    END IF;
  END IF;
  IF p_type NOT IN ('entrada','salida') THEN RAISE EXCEPTION 'Tipo de movimiento inválido'; END IF;
  IF p_quantity IS NULL OR p_quantity <= 0 THEN RAISE EXCEPTION 'Cantidad inválida'; END IF;
  SELECT id, name, current_stock INTO prod FROM public.products
    WHERE id = p_product_id AND company_id = cid FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Producto no encontrado'; END IF;
  new_stock := CASE WHEN p_type = 'entrada' THEN prod.current_stock + p_quantity ELSE prod.current_stock - p_quantity END;
  IF new_stock < 0 AND NOT (p_allow_negative AND (public.has_role(auth.uid(),'admin') OR public.has_role(auth.uid(),'manager'))) THEN
    RAISE EXCEPTION 'Stock insuficiente de % (disponible %)', prod.name, prod.current_stock USING ERRCODE = 'P0001';
  END IF;
  INSERT INTO public.stock_movements (company_id, product_id, user_id, type, quantity, reason, sale_type, logistics, movement_date, client_op_id)
  VALUES (cid, p_product_id, auth.uid(), p_type, p_quantity, p_reason, p_sale_type, p_logistics, COALESCE(p_movement_date, now()), p_op_id)
  RETURNING id INTO existing;
  UPDATE public.products SET current_stock = new_stock WHERE id = p_product_id AND company_id = cid;
  RETURN jsonb_build_object('movement_id', existing.id, 'stock', new_stock, 'duplicate', false);
END $$;

-- has_role: only own roles or same-company users, within the current company
CREATE OR REPLACE FUNCTION public.has_role(_user_id uuid, _role app_role)
 RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $$
  SELECT EXISTS(
    SELECT 1 FROM public.user_roles ur
    WHERE ur.user_id = _user_id AND ur.role = _role
      AND ur.company_id = public.current_company_id()
  );
$$;

-- is_company_admin: derive from user_roles only
CREATE OR REPLACE FUNCTION public.is_company_admin()
 RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $$
  SELECT EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = auth.uid() AND company_id = public.current_company_id() AND role = 'admin');
$$;
