CREATE OR REPLACE FUNCTION public.handle_new_user()
 RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $$
DECLARE new_company_id UUID; company_name TEXT;
  lifetime boolean := lower(NEW.email) IN ('backhome.contacto@gmail.com');
BEGIN
  company_name := COALESCE(NEW.raw_user_meta_data->>'company_name', 'Mi Empresa');
  INSERT INTO public.companies (name, subscription_status, plan_type, trial_end)
  VALUES (company_name, 'active', CASE WHEN lifetime THEN 'lifetime' ELSE 'free' END, '2999-12-31'::timestamptz)
  RETURNING id INTO new_company_id;
  INSERT INTO public.users (id, company_id, email, role) VALUES (NEW.id, new_company_id, NEW.email, 'admin');
  INSERT INTO public.user_roles (company_id, user_id, role) VALUES (new_company_id, NEW.id, 'admin')
  ON CONFLICT (user_id, role) DO NOTHING;
  RETURN NEW;
END $$;
UPDATE public.companies SET subscription_status='active', plan_type='free', trial_end='2999-12-31'
WHERE subscription_status='trial';