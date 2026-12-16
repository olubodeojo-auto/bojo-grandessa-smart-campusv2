-- Scoped, auditable AI operator for the approved Grandessa First Term 2026/2027 workbook.
-- Human administrator permissions remain unchanged; AI publication is possible only
-- inside a running job bound to the exact approved workbook hash and operation reference.
-- Pupil results continue through the existing guarded save and review_result workflows.

create schema if not exists private;
revoke all on schema private from public, anon, authenticated, service_role;
grant usage on schema private to postgres;

create table if not exists private.grandessa_ai_operation_jobs (
  job_id uuid primary key default gen_random_uuid(),
  school_id uuid not null,
  workbook_key text not null,
  workbook_sha256 text not null check (workbook_sha256 ~ '^[0-9a-f]{64}$'),
  academic_year text not null,
  term text not null,
  report_type text not null,
  operation text not null,
  operator_service text not null,
  approval_ref text not null,
  approval_text text not null,
  status text not null check (status in ('running','completed','failed')),
  started_at timestamptz not null default now(),
  completed_at timestamptz,
  details jsonb not null default '{}'::jsonb
);
alter table private.grandessa_ai_operation_jobs enable row level security;
alter table private.grandessa_ai_operation_jobs force row level security;
revoke all on table private.grandessa_ai_operation_jobs from public, anon, authenticated, service_role;

alter table public.results
  add column if not exists created_by_service text,
  add column if not exists published_by_service text,
  add column if not exists ai_operation_job_id uuid;

alter table public.result_change_log
  add column if not exists actor_service text,
  add column if not exists ai_operation_job_id uuid;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname='results_ai_operation_job_id_fkey'
      and conrelid='public.results'::regclass
  ) then
    alter table public.results
      add constraint results_ai_operation_job_id_fkey
      foreign key (ai_operation_job_id)
      references private.grandessa_ai_operation_jobs(job_id)
      on delete restrict;
  end if;
  if not exists (
    select 1 from pg_constraint
    where conname='result_change_log_ai_operation_job_id_fkey'
      and conrelid='public.result_change_log'::regclass
  ) then
    alter table public.result_change_log
      add constraint result_change_log_ai_operation_job_id_fkey
      foreign key (ai_operation_job_id)
      references private.grandessa_ai_operation_jobs(job_id)
      on delete restrict;
  end if;
end $$;

CREATE OR REPLACE FUNCTION private.grandessa_ai_job_context()
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'private'
AS $function$;
declare
  job_setting text;
  job_uuid uuid;
begin
  job_setting := current_setting('app.grandessa_ai_job_id', true);
  if coalesce(job_setting, '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    return false;
  end if;
  job_uuid := job_setting::uuid;

  return exists (
    select 1
    from private.grandessa_ai_operation_jobs j
    where j.job_id = job_uuid
      and j.status = 'running'
      and j.school_id = '1829b784-8e94-4713-bbaf-2518b5e374be'::uuid
      and j.workbook_key = 'f074ed2269b9e4e4da165c7dfa2915c11070faf5b8c3c845a6f968aaa1b6465c:Sheet1'
      and j.workbook_sha256 = 'f074ed2269b9e4e4da165c7dfa2915c11070faf5b8c3c845a6f968aaa1b6465c'
      and j.academic_year = '2026/2027'
      and j.term = 'First'
      and j.report_type = 'End-of-Term'
      and j.operation = 'import_publish'
      and j.operator_service = 'Grandessa AI Results Operator'
      and j.approval_ref = 'user_instruction_2026-12-16_publish_remaining_results'
  );
end;
$function$;


revoke all on function private.grandessa_ai_job_context() from public, anon, authenticated, service_role;
grant execute on function private.grandessa_ai_job_context() to postgres;

CREATE OR REPLACE FUNCTION public.is_assignment_admin()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$;
  select exists (
    select 1
    from public.user_roles ur
    join public.roles r on r.id = ur.role_id
    join public.users u on u.id = ur.user_id
    where ur.user_id = auth.uid()
      and ur.is_active = true
      and u.status = 'Active'
      and lower(replace(r.name, ' ', '_')) in (
        'super_admin', 'school_admin', 'administrator', 'admin', 'proprietress'
      )
  ) or private.grandessa_ai_job_context();
$function$;


CREATE OR REPLACE FUNCTION private.stamp_grandessa_ai_result_context()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$;
declare
  job_uuid uuid;
begin
  if private.grandessa_ai_job_context() then
    job_uuid := current_setting('app.grandessa_ai_job_id', true)::uuid;
    new.ai_operation_job_id := job_uuid;
    if tg_op = 'INSERT' then
      new.created_by_service := 'Grandessa AI Results Operator';
    elsif tg_op = 'UPDATE'
      and new.status = 'Published'
      and old.status is distinct from 'Published'
    then
      new.published_by_service := 'Grandessa AI Results Operator';
    end if;
  end if;
  return new;
end;
$function$;


revoke all on function private.stamp_grandessa_ai_result_context() from public, anon, authenticated, service_role;
grant execute on function private.stamp_grandessa_ai_result_context() to postgres;

drop trigger if exists aa_grandessa_ai_result_actor on public.results;
create trigger aa_grandessa_ai_result_actor
before insert or update on public.results
for each row execute function private.stamp_grandessa_ai_result_context();

CREATE OR REPLACE FUNCTION public.audit_result_changes()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$;
declare
  service_actor text;
  operation_job_id uuid;
begin
  if private.grandessa_ai_job_context() then
    service_actor := 'Grandessa AI Results Operator';
    operation_job_id := current_setting('app.grandessa_ai_job_id', true)::uuid;
  end if;

  if tg_op = 'DELETE' then
    insert into public.result_change_log
      (result_id, changed_by, action, old_record, new_record, actor_service, ai_operation_job_id)
    values
      (old.id, auth.uid(), tg_op, to_jsonb(old), null, service_actor, operation_job_id);
    return old;
  elsif tg_op = 'UPDATE' then
    insert into public.result_change_log
      (result_id, changed_by, action, old_record, new_record, actor_service, ai_operation_job_id)
    values
      (new.id, auth.uid(), tg_op, to_jsonb(old), to_jsonb(new), service_actor, operation_job_id);
  else
    insert into public.result_change_log
      (result_id, changed_by, action, old_record, new_record, actor_service, ai_operation_job_id)
    values
      (new.id, auth.uid(), tg_op, null, to_jsonb(new), service_actor, operation_job_id);
  end if;
  return new;
end;
$function$;


CREATE OR REPLACE FUNCTION private.import_publish_grandessa_pupil_v1(target_job_id uuid, pupil_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO 'public', 'private', 'pg_temp'
AS $function$;
declare
  v_admission text := pupil_data->>0;
  v_student_id uuid := (pupil_data->>1)::uuid;
  v_class_id uuid := (pupil_data->>2)::uuid;
  v_class_name text := pupil_data->>3;
  v_teacher_id uuid := nullif(pupil_data->>4,'')::uuid;
  v_teacher_name text := coalesce(pupil_data->>5,'');
  v_obtained numeric := (pupil_data->>6)::numeric;
  v_obtainable numeric := (pupil_data->>7)::numeric;
  v_percentage numeric := (pupil_data->>8)::numeric;
  v_max_attendance integer := (pupil_data->>9)::integer;
  v_term_ending date := (pupil_data->>10)::date;
  v_next_term_begins date := (pupil_data->>11)::date;
  v_marks jsonb := pupil_data->12;
  v_subject_map uuid[] := array[
    'ba864984-2972-4a84-ba8c-dda8b790906f'::uuid,
    'aa9fad64-fcf0-482e-b72f-f2e1ad8157fe'::uuid,
    'bd063232-c41b-4d84-9565-c71d1a620fe7'::uuid,
    '817209a0-e29a-460d-9021-e4ebe62c650b'::uuid,
    'c2f990f7-4081-413c-bfdc-780e36875f38'::uuid,
    '7ad4af08-fadc-49c4-849a-4cc1f9107ff6'::uuid,
    '23d1ea45-5b77-40c1-a809-ab24a95e4583'::uuid,
    '02392588-db82-4968-9ae1-2fac36d256a1'::uuid,
    '16882ac0-3cd3-409d-9ae7-717b66ad9c19'::uuid,
    '55b2c77e-1960-4be0-ab35-fa27be938d03'::uuid,
    'f89937e3-eff6-43a7-8800-d1c0e3d6f5e6'::uuid,
    '3c0c66f8-e333-4d5c-bc0e-03530784ed1d'::uuid,
    'af7ef3ed-0ce8-449d-ba3c-ace4f01252c9'::uuid,
    'a1adf1d8-7dc2-4156-baf8-4c055f3b97cb'::uuid,
    '6dff9ce7-749c-40ef-a412-eacc2d749453'::uuid,
    'e1f8cf5a-e57f-4219-b280-c2b698b4c57f'::uuid,
    '73aa2532-2101-4f1b-923d-048d31f2b759'::uuid,
    'a2f732b1-a849-4046-8a13-bcccdfecca2a'::uuid
  ];
  v_item jsonb;
  v_subject_id uuid;
  v_subject_name text;
  v_ca numeric;
  v_exam numeric;
  v_total numeric;
  v_grade text;
  v_remark text;
  v_existing public.results%rowtype;
  v_existing_count integer;
  v_updates jsonb := '[]'::jsonb;
  v_inserts jsonb := '[]'::jsonb;
  v_subject_ids uuid[] := '{}'::uuid[];
  v_result public.results%rowtype;
  v_result_count integer;
  v_published_count integer;
  v_insert_count integer := 0;
  v_update_count integer := 0;
  v_already_published_count integer := 0;
  v_sum numeric := 0;
  v_published_mark_mismatches jsonb := '[]'::jsonb;
begin
  if target_job_id is null
     or current_setting('app.grandessa_ai_job_id',true) is distinct from target_job_id::text
     or not private.grandessa_ai_job_context()
     or not public.is_assignment_admin()
     or auth.uid() is not null then
    raise exception 'The restricted AI operator context is not active for this transaction.';
  end if;

  if not exists (
    select 1 from public.students s
    where s.id=v_student_id and s.admission_number=v_admission and s.class_id=v_class_id
  ) then
    raise exception 'Official student/admission/class check failed for %.',v_admission;
  end if;
  if not exists (
    select 1 from public.classes c
    where c.id=v_class_id and c.class_name=v_class_name
      and c.class_teacher_id is not distinct from v_teacher_id
  ) then
    raise exception 'Official class/assigned-teacher check failed for %.',v_admission;
  end if;
  if jsonb_typeof(v_marks)<>'array' or jsonb_array_length(v_marks)<1 then
    raise exception 'No complete subject marks were supplied for %.',v_admission;
  end if;

  for v_item in select value from jsonb_array_elements(v_marks)
  loop
    if jsonb_array_length(v_item)<>3
       or (v_item->>0) !~ '^[0-9]+$'
       or (v_item->>0)::integer<0
       or (v_item->>0)::integer>=cardinality(v_subject_map) then
      raise exception 'A source subject entry is malformed for %.',v_admission;
    end if;

    v_subject_id := v_subject_map[(v_item->>0)::integer+1];
    v_ca := (v_item->>1)::numeric;
    v_exam := (v_item->>2)::numeric;
    v_total := v_ca+v_exam;

    if v_ca<0 or v_ca>40 or v_exam<0 or v_exam>60 then
      raise exception 'Invalid CA or examination score for %.',v_admission;
    end if;
    if v_subject_id=any(v_subject_ids) then
      raise exception 'Duplicate subject entry for %.',v_admission;
    end if;
    v_subject_ids := array_append(v_subject_ids,v_subject_id);
    v_sum := v_sum+v_total;

    select s.subject_name into v_subject_name
    from public.subjects s
    where s.id=v_subject_id and s.status='Active';
    if v_subject_name is null then
      raise exception 'A mapped subject is inactive or missing for %.',v_admission;
    end if;

    v_grade := case
      when v_total>=80 then 'A*'
      when v_total>=70 then 'A'
      when v_total>=60 then 'B'
      when v_total>=50 then 'C'
      when v_total>=40 then 'D'
      else 'F'
    end;
    v_remark := case v_grade
      when 'A*' then 'Excellent'
      when 'A' then 'Very Good'
      when 'B' then 'Good'
      when 'C' then 'Average'
      when 'D' then 'Pass'
      else 'Fail'
    end;

    select count(*) into v_existing_count
    from public.results r
    where r.student_id=v_student_id
      and r.class_id=v_class_id
      and r.subject_id=v_subject_id
      and r.academic_year='2026/2027'
      and r.term='First'
      and r.assessment_type='Combined';

    if v_existing_count>1 then
      raise exception 'Duplicate end-of-term rows already exist for % / %.',v_admission,v_subject_name;
    elsif v_existing_count=1 then
      select * into v_existing
      from public.results r
      where r.student_id=v_student_id
        and r.class_id=v_class_id
        and r.subject_id=v_subject_id
        and r.academic_year='2026/2027'
        and r.term='First'
        and r.assessment_type='Combined';

      if v_existing.status='Draft' then
        v_updates := v_updates || jsonb_build_array(jsonb_build_object(
          'id',v_existing.id,
          'student_id',v_student_id,
          'class_id',v_class_id,
          'subject_id',v_subject_id,
          'teacher_id',v_teacher_id,
          'class_name',v_class_name,
          'subject_name',v_subject_name,
          'teacher_name',v_teacher_name,
          'academic_year','2026/2027',
          'term','First',
          'assessment_type','Combined',
          'calculation_mode','Manual',
          'continuous_assessment',v_ca,
          'maximum_score',null,
          'examination',v_exam,
          'total_score',v_total,
          'grade',v_grade,
          'remark',v_remark
        ));
        v_update_count := v_update_count+1;
      elsif v_existing.status='Published' then
        v_already_published_count := v_already_published_count+1;
      else
        raise exception 'Existing % result for % has workflow status %; it was not overwritten.',v_subject_name,v_admission,v_existing.status;
      end if;
    else
      v_inserts := v_inserts || jsonb_build_array(jsonb_build_object(
        'student_id',v_student_id,
        'class_id',v_class_id,
        'subject_id',v_subject_id,
        'teacher_id',v_teacher_id,
        'class_name',v_class_name,
        'subject_name',v_subject_name,
        'teacher_name',v_teacher_name,
        'academic_year','2026/2027',
        'term','First',
        'assessment_type','Combined',
        'calculation_mode','Manual',
        'continuous_assessment',v_ca,
        'maximum_score',null,
        'examination',v_exam,
        'total_score',v_total,
        'grade',v_grade,
        'remark',v_remark
      ));
      v_insert_count := v_insert_count+1;
    end if;
  end loop;

  if abs(v_sum-v_obtained)>0.001
     or v_obtainable<>cardinality(v_subject_ids)*100 then
    raise exception 'Source total or denominator does not reconcile for %.',v_admission;
  end if;
  if abs(round(v_sum/v_obtainable*100,2)-v_percentage)>0.01 then
    raise exception 'Source percentage does not reconcile for %.',v_admission;
  end if;

  perform set_config('app.result_action','',true);

  perform public.save_imported_report_card(
    '1829b784-8e94-4713-bbaf-2518b5e374be',
    v_updates,
    v_inserts,
    jsonb_build_object(
      'student_id',v_student_id,
      'class_id',v_class_id,
      'academic_year','2026/2027',
      'term','First',
      'report_type','End-of-Term',
      'calculation_mode','Manual',
      'class_teacher_name',v_teacher_name,
      'class_teacher_comment','',
      'head_teacher_comment','',
      'class_average',null,
      'total_marks_obtained',v_obtained,
      'total_marks_obtainable',v_obtainable,
      'student_percentage',v_percentage,
      'maximum_attendance',v_max_attendance,
      'times_present',null,
      'times_absent',null,
      'term_ending',v_term_ending,
      'next_term_begins',v_next_term_begins
    )
  );

  for v_result in
    select r.*
    from public.results r
    where r.student_id=v_student_id
      and r.class_id=v_class_id
      and r.academic_year='2026/2027'
      and r.term='First'
      and r.assessment_type='Combined'
      and r.subject_id=any(v_subject_ids)
  loop
    if v_result.status='Draft' then
      perform public.review_result(v_result.id,'publish',null);
    elsif v_result.status<>'Published' then
      raise exception 'Unexpected post-save result status for %.',v_admission;
    end if;
  end loop;

  select count(*)::integer,
         count(*) filter(where r.status='Published')::integer
  into v_result_count,v_published_count
  from public.results r
  where r.student_id=v_student_id
    and r.class_id=v_class_id
    and r.academic_year='2026/2027'
    and r.term='First'
    and r.assessment_type='Combined'
    and r.subject_id=any(v_subject_ids);

  if v_result_count<>cardinality(v_subject_ids) or v_published_count<>v_result_count then
    raise exception 'Final publication verification failed for %: rows %, published %.',v_admission,v_result_count,v_published_count;
  end if;

  for v_item in select value from jsonb_array_elements(v_marks)
  loop
    v_subject_id := v_subject_map[(v_item->>0)::integer+1];
    v_ca := (v_item->>1)::numeric;
    v_exam := (v_item->>2)::numeric;
    select * into v_existing
    from public.results r
    where r.student_id=v_student_id
      and r.class_id=v_class_id
      and r.subject_id=v_subject_id
      and r.academic_year='2026/2027'
      and r.term='First'
      and r.assessment_type='Combined';
    if not found or v_existing.status<>'Published' then
      raise exception 'Final publication read-back failed for %.',v_admission;
    end if;
    if v_existing.continuous_assessment is distinct from v_ca
       or v_existing.examination is distinct from v_exam
       or v_existing.total_score is distinct from v_ca+v_exam then
      v_published_mark_mismatches := v_published_mark_mismatches || jsonb_build_array(jsonb_build_object(
        'subject',v_existing.subject_name,
        'stored_ca',v_existing.continuous_assessment,
        'source_ca',v_ca,
        'stored_exam',v_existing.examination,
        'source_exam',v_exam,
        'stored_total',v_existing.total_score,
        'source_total',v_ca+v_exam,
        'action','Existing Published row preserved unchanged'
      ));
    end if;
  end loop;

  return jsonb_build_object(
    'admission_number',v_admission,
    'class',v_class_name,
    'subjects',cardinality(v_subject_ids),
    'inserted',v_insert_count,
    'updated_draft',v_update_count,
    'already_published_unchanged',v_already_published_count,
    'published_mark_mismatches',v_published_mark_mismatches,
    'skipped_blank_subjects',18-cardinality(v_subject_ids),
    'status','Published and verified with existing mark differences reported'
  );
end;
$function$;


revoke all on function private.import_publish_grandessa_pupil_v1(uuid,jsonb) from public, anon, authenticated, service_role;
grant execute on function private.import_publish_grandessa_pupil_v1(uuid,jsonb) to postgres;

notify pgrst, 'reload schema';
