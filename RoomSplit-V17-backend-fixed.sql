BEGIN;
ALTER TABLE public.room_members ADD COLUMN IF NOT EXISTS include_from_month date;
ALTER TABLE public.settlements ADD COLUMN IF NOT EXISTS request_id uuid;
CREATE UNIQUE INDEX IF NOT EXISTS rs_settlement_request ON public.settlements(request_id) WHERE request_id IS NOT NULL;
CREATE OR REPLACE FUNCTION public.rs_month() RETURNS date LANGUAGE sql STABLE SET search_path='' AS $roomsplit$ SELECT date_trunc('month',now() AT TIME ZONE 'Asia/Kolkata')::date $roomsplit$;
CREATE OR REPLACE FUNCTION public.initialize_month_members() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $roomsplit$
BEGIN
 INSERT INTO public.monthly_members(fund_id,user_id,included) SELECT NEW.id,user_id,true FROM public.room_members WHERE room_id=NEW.room_id AND active AND (include_from_month IS NULL OR include_from_month<=NEW.month) ON CONFLICT DO NOTHING;
 RETURN NEW;
END $roomsplit$;
CREATE OR REPLACE FUNCTION public.rs_membership(p_room uuid,p_user uuid,p_current boolean) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $roomsplit$
DECLARE f uuid;
BEGIN
 UPDATE public.room_members SET include_from_month=CASE WHEN p_current THEN public.rs_month() ELSE (public.rs_month()+interval '1 month')::date END WHERE room_id=p_room AND user_id=p_user;
 SELECT id INTO f FROM public.monthly_funds WHERE room_id=p_room AND month=public.rs_month() FOR UPDATE;
 IF f IS NOT NULL AND p_current THEN INSERT INTO public.monthly_members(fund_id,user_id,included) VALUES(f,p_user,true) ON CONFLICT(fund_id,user_id) DO UPDATE SET included=true; END IF;
END $roomsplit$;
CREATE OR REPLACE FUNCTION public.rs_add_member(p_room uuid,p_username text,p_current boolean) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $roomsplit$
DECLARE u uuid;
BEGIN
 IF auth.uid() IS NULL OR NOT public.is_room_member(p_room) THEN RAISE EXCEPTION 'Room access denied'; END IF;
 PERFORM 1 FROM public.rooms WHERE id=p_room FOR UPDATE;
 SELECT id INTO u FROM public.profiles WHERE username=lower(trim(p_username));
 IF u IS NULL THEN RAISE EXCEPTION 'Username not found'; END IF;
 IF EXISTS(SELECT 1 FROM public.room_members WHERE room_id=p_room AND user_id=u AND active) THEN RAISE EXCEPTION 'Already a member'; END IF;
 PERFORM public.add_member(p_room,p_username);
 PERFORM public.rs_membership(p_room,u,p_current);
END $roomsplit$;
CREATE OR REPLACE FUNCTION public.rs_join(p_code text,p_current boolean) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $roomsplit$
DECLARE r uuid; was_active boolean;
BEGIN
 IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Sign in first'; END IF;
 SELECT id INTO r FROM public.rooms WHERE lower(room_code)=lower(trim(p_code)) FOR UPDATE;
 IF r IS NULL THEN RAISE EXCEPTION 'Room not found'; END IF;
 SELECT active INTO was_active FROM public.room_members WHERE room_id=r AND user_id=auth.uid();
 IF was_active IS TRUE THEN RETURN r; END IF;
 r:=public.join_room(p_code);
 PERFORM public.rs_membership(r,auth.uid(),p_current);
 RETURN r;
END $roomsplit$;
CREATE OR REPLACE FUNCTION public.rs_remove_member(p_room uuid,p_user uuid) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $roomsplit$
BEGIN
 IF auth.uid() IS NULL OR NOT public.is_room_member(p_room) THEN RAISE EXCEPTION 'Room access denied'; END IF;
 PERFORM 1 FROM public.rooms WHERE id=p_room FOR UPDATE;
 IF EXISTS(SELECT 1 FROM public.monthly_funds WHERE room_id=p_room AND month=public.rs_month() AND maintainer_id=p_user) THEN RAISE EXCEPTION 'Change the current maintainer first'; END IF;
 -- Soft removal: retain this month and all prior snapshots and outstanding amounts.
 PERFORM public.remove_member(p_room,p_user);
END $roomsplit$;
CREATE OR REPLACE FUNCTION public.rs_save_plan(p_room uuid,p_month date,p_budget numeric,p_keeper uuid,p_paid jsonb,p_confirm boolean) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $roomsplit$
DECLARE f record; old_keeper uuid; bal numeric; rec record; changed boolean;
BEGIN
 IF auth.uid() IS NULL OR NOT public.is_room_member(p_room) THEN RAISE EXCEPTION 'Room access denied'; END IF;
 IF p_month IS NULL OR p_month<>public.rs_month() OR p_budget IS NULL OR p_budget<=0 OR p_budget>100000000 OR jsonb_typeof(p_paid)<>'object' THEN RAISE EXCEPTION 'Invalid current month setup'; END IF;
 PERFORM 1 FROM public.rooms WHERE id=p_room FOR UPDATE;
 IF NOT EXISTS(SELECT 1 FROM public.room_members WHERE room_id=p_room AND user_id=p_keeper AND active AND (include_from_month IS NULL OR include_from_month<=p_month)) THEN RAISE EXCEPTION 'Choose an active monthly member'; END IF;
 SELECT * INTO f FROM public.monthly_funds WHERE room_id=p_room AND month=p_month FOR UPDATE;
 IF f.id IS NULL THEN
  INSERT INTO public.monthly_funds(room_id,month,monthly_amount,maintainer_id) VALUES(p_room,p_month,p_budget,p_keeper) RETURNING * INTO f;
 ELSE
  old_keeper:=f.maintainer_id;
  IF old_keeper IS DISTINCT FROM p_keeper THEN
   IF auth.uid() IS DISTINCT FROM old_keeper AND old_keeper IS NOT NULL THEN RAISE EXCEPTION 'Only the current maintainer can transfer responsibility'; END IF;
   IF old_keeper IS NOT NULL AND p_confirm IS NOT TRUE THEN RAISE EXCEPTION 'Confirm physical cash transfer'; END IF;
   IF old_keeper IS NOT NULL AND EXISTS(SELECT 1 FROM public.get_member_finances(f.id) WHERE member_id=p_keeper AND total_to_receive>0) THEN RAISE EXCEPTION 'Settle the new maintainer’s outstanding money first'; END IF;
   bal:=public.get_room_balance(f.id);
   IF bal<0 THEN RAISE EXCEPTION 'Resolve negative room balance first'; END IF;
   INSERT INTO public.maintainer_history(fund_id,old_maintainer_id,new_maintainer_id,transferred_amount) VALUES(f.id,old_keeper,p_keeper,bal);
  END IF;
  UPDATE public.monthly_funds SET monthly_amount=p_budget,maintainer_id=p_keeper WHERE id=f.id;
 END IF;
 FOR rec IN SELECT key::uuid AS u,value::numeric AS a FROM jsonb_each_text(p_paid) LOOP
  IF rec.a IS NULL OR rec.a<0 OR rec.a>100000000 OR NOT EXISTS(SELECT 1 FROM public.monthly_members WHERE fund_id=f.id AND user_id=rec.u AND included) THEN RAISE EXCEPTION 'Invalid member or contribution'; END IF;
  INSERT INTO public.contributions(fund_id,user_id,amount) VALUES(f.id,rec.u,rec.a) ON CONFLICT(fund_id,user_id) DO UPDATE SET amount=excluded.amount,updated_at=now();
 END LOOP;
 IF public.get_room_balance(f.id)<0 THEN RAISE EXCEPTION 'Change would make room balance negative'; END IF;
 IF EXISTS(SELECT 1 FROM public.get_member_finances(f.id) WHERE amount_received>extra_money) THEN RAISE EXCEPTION 'Change would invalidate previously recorded payments'; END IF;
END $roomsplit$;
CREATE OR REPLACE FUNCTION public.rs_expense(p_fund uuid,p_action text,p_id uuid,p_item text,p_amount numeric,p_source text) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $roomsplit$
DECLARE f record; e record;
BEGIN
 IF auth.uid() IS NULL OR NOT public.can_access_fund(p_fund) THEN RAISE EXCEPTION 'Room access denied'; END IF;
 SELECT * INTO f FROM public.monthly_funds WHERE id=p_fund FOR UPDATE;
 IF f.month<>public.rs_month() THEN RAISE EXCEPTION 'Past months are read-only'; END IF;
 IF p_action NOT IN ('add','edit','delete') THEN RAISE EXCEPTION 'Unknown action'; END IF;
 IF p_action<>'delete' AND (p_item IS NULL OR trim(p_item)='' OR p_amount IS NULL OR p_amount<=0 OR p_amount>100000000 OR p_source IS NULL OR p_source NOT IN ('personal','room_fund')) THEN RAISE EXCEPTION 'Invalid expense'; END IF;
 IF p_action='add' THEN
  IF NOT EXISTS(SELECT 1 FROM public.monthly_members WHERE fund_id=p_fund AND user_id=auth.uid() AND included) THEN RAISE EXCEPTION 'You are not included this month'; END IF;
  IF p_source='room_fund' AND auth.uid() IS DISTINCT FROM f.maintainer_id THEN RAISE EXCEPTION 'Only maintainer may spend room money'; END IF;
  INSERT INTO public.expenses(id,fund_id,user_id,item_name,amount,payment_source) VALUES(p_id,p_fund,auth.uid(),trim(p_item),p_amount,p_source);
 ELSE
  SELECT * INTO e FROM public.expenses WHERE id=p_id AND fund_id=p_fund;
  IF e.id IS NULL OR (e.user_id IS DISTINCT FROM auth.uid() AND NOT (p_action='edit' AND e.payment_source IS NULL AND auth.uid()=f.maintainer_id)) THEN RAISE EXCEPTION 'Expense access denied'; END IF;
  IF p_action='edit' AND p_source='room_fund' AND auth.uid() IS DISTINCT FROM f.maintainer_id AND e.payment_source IS DISTINCT FROM 'room_fund' THEN RAISE EXCEPTION 'Only maintainer can classify collected room money'; END IF;
  IF p_action='delete' THEN DELETE FROM public.expenses WHERE id=p_id; ELSE UPDATE public.expenses SET item_name=trim(p_item),amount=p_amount,payment_source=p_source,updated_at=now() WHERE id=p_id; END IF;
 END IF;
 IF public.get_room_balance(p_fund)<0 THEN RAISE EXCEPTION 'Insufficient collected room money'; END IF;
 IF EXISTS(SELECT 1 FROM public.get_member_finances(p_fund) WHERE amount_received>extra_money) THEN RAISE EXCEPTION 'Change would invalidate previously recorded payments'; END IF;
END $roomsplit$;
CREATE OR REPLACE FUNCTION public.rs_record_payment(p_fund_id uuid,p_member_id uuid,p_amount numeric,p_request uuid) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $roomsplit$
DECLARE f record; owed numeric; prev record;
BEGIN
 IF auth.uid() IS NULL OR auth.uid()<>p_member_id OR NOT public.can_access_fund(p_fund_id) THEN RAISE EXCEPTION 'Only recipient may confirm payment'; END IF;
 IF p_request IS NULL OR p_amount IS NULL OR p_amount<=0 OR p_amount>100000000 THEN RAISE EXCEPTION 'Invalid payment'; END IF;
 SELECT * INTO f FROM public.monthly_funds WHERE id=p_fund_id FOR UPDATE;
 SELECT * INTO prev FROM public.settlements WHERE request_id=p_request;
 IF prev.id IS NOT NULL THEN IF prev.fund_id=p_fund_id AND prev.member_id=p_member_id AND prev.amount=p_amount THEN RETURN; ELSE RAISE EXCEPTION 'Duplicate request'; END IF; END IF;
 SELECT total_to_receive INTO owed FROM public.get_member_finances(p_fund_id) WHERE member_id=p_member_id;
 IF f.maintainer_id IS NULL OR f.maintainer_id=p_member_id OR owed IS NULL OR p_amount>owed THEN RAISE EXCEPTION 'Payment exceeds amount owed'; END IF;
 IF p_amount>public.get_room_balance(p_fund_id) THEN RAISE EXCEPTION 'Insufficient room balance'; END IF;
 INSERT INTO public.settlements(fund_id,maintainer_id,member_id,amount,request_id) VALUES(p_fund_id,f.maintainer_id,p_member_id,p_amount,p_request);
END $roomsplit$;
-- Close legacy client write paths. Existing deployed versions must be replaced after this migration.
REVOKE INSERT,UPDATE,DELETE ON public.monthly_funds,public.contributions,public.expenses FROM anon,authenticated,PUBLIC;
REVOKE UPDATE(item_name,amount,payment_source,updated_at) ON public.expenses FROM anon,authenticated,PUBLIC;
REVOKE ALL ON FUNCTION public.rs_membership(uuid,uuid,boolean),public.add_member(uuid,text),public.join_room(text),public.remove_member(uuid,uuid),public.record_payment(uuid,uuid,numeric) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.rs_add_member(uuid,text,boolean),public.rs_join(text,boolean),public.rs_remove_member(uuid,uuid),public.rs_save_plan(uuid,date,numeric,uuid,jsonb,boolean),public.rs_expense(uuid,text,uuid,text,numeric,text),public.rs_record_payment(uuid,uuid,numeric,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.rs_add_member(uuid,text,boolean),public.rs_join(text,boolean),public.rs_remove_member(uuid,uuid),public.rs_save_plan(uuid,date,numeric,uuid,jsonb,boolean),public.rs_expense(uuid,text,uuid,text,numeric,text),public.rs_record_payment(uuid,uuid,numeric,uuid) TO authenticated;
COMMIT;

SELECT 'RoomSplit V17 backend installed' AS result;
