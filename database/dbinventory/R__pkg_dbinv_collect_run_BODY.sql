-- ============================================================================
-- R__pkg_dbinv_collect_run_BODY.sql
-- ----------------------------------------------------------------------------
-- Body of pkg_dbinv_collect_run: see R__pkg_dbinv_collect_run.sql for the
-- statuses, the rollback order and the error codes.
-- ============================================================================

create or replace package body pkg_dbinv_collect_run as

   -- ORACLE, MSSQL or POSTGRES, whatever the case of the argument; -20801 else.
   function norm_engine ( p_engine varchar2 ) return varchar2 is
      l_engine varchar2(16) := upper(trim(p_engine));
   begin
      if l_engine is null or l_engine not in ( 'ORACLE', 'MSSQL', 'POSTGRES' ) then
         raise_application_error(-20801, 'Moteur inconnu : "' || p_engine || '" (ORACLE, MSSQL ou POSTGRES attendu)');
      end if;
      return l_engine;
   end norm_engine;

   -- Serialises the writers of one engine: the status change touches several
   -- rows of the engine, and two loads of the same engine must not both leave
   -- a LOADED run.
   procedure lock_engine ( p_engine varchar2 ) is
      cursor c is select collect_run_id from collect_run where engine = p_engine for update;
   begin
      open c;
      close c;
   end lock_engine;

   function collect_id_time ( p_collect_id varchar2 ) return date is
   begin
      if regexp_like(p_collect_id, '^COLL_ID_[0-9]{8}_[0-9]{6}$') then
         return to_date(substr(p_collect_id, 9, 8) || substr(p_collect_id, 18, 6)
                        default null on conversion error, 'YYYYMMDDHH24MISS');
      elsif regexp_like(p_collect_id, '^COLL_ID_[0-9]{8}$') then
         return to_date(substr(p_collect_id, 9, 8) default null on conversion error, 'YYYYMMDD');
      end if;
      return null;
   end collect_id_time;

   procedure register_run (
      p_engine       varchar2,
      p_collect_id   varchar2,
      p_started_at   date   default null,
      p_ended_at     date   default null,
      p_target_count number default null,
      p_failed_count number default null
   ) is
      l_engine     varchar2(16) := norm_engine(p_engine);
      l_collect_id varchar2(32) := trim(p_collect_id);
      l_status     collect_run.status%type;
   begin
      if l_collect_id is null then
         raise_application_error(-20802, 'collect_id manquant pour le passage ' || l_engine);
      end if;
      lock_engine(l_engine);

      begin
         select status into l_status
           from collect_run
          where engine = l_engine and collect_id = l_collect_id;
      exception
         when no_data_found then l_status := null;
      end;
      if l_status = 'RETIRED' then
         raise_application_error(-20803, 'Le passage ' || l_engine || ' ' || l_collect_id
            || ' a été retiré : il ne se recharge pas.');
      end if;

      update collect_run
         set status = 'SUPERSEDED'
       where engine = l_engine
         and status = 'LOADED'
         and collect_id <> l_collect_id;

      merge into collect_run t
      using ( select l_collect_id collect_id, l_engine engine from dual ) s
         on ( t.collect_id = s.collect_id and t.engine = s.engine )
       when matched then update set
            t.status       = 'LOADED',
            t.loaded_at    = sysdate,
            t.started_at   = coalesce(p_started_at, t.started_at),
            t.ended_at     = coalesce(p_ended_at, t.ended_at),
            t.target_count = coalesce(p_target_count, t.target_count),
            t.failed_count = coalesce(p_failed_count, t.failed_count)
       when not matched then insert
            ( collect_id, engine, started_at, ended_at, target_count, failed_count, status, loaded_at )
            values ( s.collect_id, s.engine, p_started_at, p_ended_at, p_target_count, p_failed_count, 'LOADED', sysdate );
   end register_run;

   function register_from_staging ( p_engine varchar2 ) return varchar2 is
      l_engine     varchar2(16) := norm_engine(p_engine);
      l_anchor     varchar2(32);
      l_meta_rows  pls_integer;
      l_meta_id    varchar2(32);
      l_started    date;
      l_ended      date;
      l_targets    number;
      l_failed     number;
   begin
      -- The data itself: the inventory anchor of the engine. max() because a
      -- collect script launched alone stamps its own collect_id.
      -- The metadata: one row, written at the end of the run.
      case l_engine
         when 'ORACLE' then
            select max(collect_id) into l_anchor from oracle_hosts;
            select count(*), max(collect_id), max(started_at), max(ended_at), max(target_count), max(failed_count)
              into l_meta_rows, l_meta_id, l_started, l_ended, l_targets, l_failed
              from oracle_collect_run;
         when 'MSSQL' then
            select max(collect_id) into l_anchor from mssql_hosts;
            select count(*), max(collect_id), max(started_at), max(ended_at), max(target_count), max(failed_count)
              into l_meta_rows, l_meta_id, l_started, l_ended, l_targets, l_failed
              from mssql_collect_run;
         when 'POSTGRES' then
            select max(collect_id) into l_anchor from postgres_hosts;
            select count(*), max(collect_id), max(started_at), max(ended_at), max(target_count), max(failed_count)
              into l_meta_rows, l_meta_id, l_started, l_ended, l_targets, l_failed
              from postgres_collect_run;
      end case;

      if l_meta_rows = 1 and l_meta_id is not null and ( l_anchor is null or l_anchor = l_meta_id ) then
         register_run(l_engine, l_meta_id, l_started, l_ended, l_targets, l_failed);
         dbms_output.put_line('Passage ' || l_engine || ' ' || l_meta_id || ' enregistré (métadonnées du passage).');
         return l_meta_id;
      end if;

      if l_anchor is null then
         dbms_output.put_line('ATTENTION : aucun collect_id dans le staging ' || l_engine
            || ' : aucun passage enregistré.');
         return null;
      end if;

      if l_meta_rows > 0 then
         dbms_output.put_line('ATTENTION : métadonnées ' || l_engine || ' ignorées ('
            || l_meta_rows || ' ligne(s), collect_id ' || nvl(l_meta_id, 'vide')
            || ') : elles ne décrivent pas les données chargées (' || l_anchor || ').');
      end if;
      register_run(l_engine, l_anchor);
      dbms_output.put_line('Passage ' || l_engine || ' ' || l_anchor
         || ' enregistré sans métadonnées (collect_id lu dans le staging).');
      return l_anchor;
   end register_from_staging;

   procedure retire_run (
      p_engine     varchar2,
      p_collect_id varchar2,
      p_reason     varchar2,
      p_retired_by varchar2 default null
   ) is
      l_engine     varchar2(16) := norm_engine(p_engine);
      l_collect_id varchar2(32) := trim(p_collect_id);
      l_status     collect_run.status%type;
      l_others     pls_integer;
   begin
      if trim(p_reason) is null then
         raise_application_error(-20806, 'Raison obligatoire pour retirer un passage.');
      end if;
      lock_engine(l_engine);

      begin
         select status into l_status
           from collect_run
          where engine = l_engine and collect_id = l_collect_id;
      exception
         when no_data_found then
            raise_application_error(-20804, 'Passage inconnu : ' || l_engine || ' ' || l_collect_id);
      end;

      if l_status = 'RETIRED' then
         raise_application_error(-20805, 'Le passage ' || l_engine || ' ' || l_collect_id || ' est déjà retiré.');
      end if;
      if l_status = 'LOADED' then
         raise_application_error(-20807, 'Le passage ' || l_engine || ' ' || l_collect_id
            || ' est le passage courant : recharger d''abord le passage qui le remplace.');
      end if;

      select count(*) into l_others
        from collect_run
       where engine = l_engine
         and status <> 'RETIRED'
         and collect_id <> l_collect_id;
      if l_others = 0 then
         raise_application_error(-20808, 'Le passage ' || l_engine || ' ' || l_collect_id
            || ' est le seul passage valide du moteur : il ne se retire pas.');
      end if;

      update collect_run
         set status         = 'RETIRED',
             retired_at     = sysdate,
             retired_by     = substr(coalesce(trim(p_retired_by), sys_context('userenv', 'os_user'), user), 1, 128),
             retired_reason = substr(trim(p_reason), 1, 1000)
       where engine = l_engine and collect_id = l_collect_id;
   end retire_run;

   function run_status ( p_engine varchar2, p_collect_id varchar2 ) return varchar2 is
      l_engine     varchar2(16) := norm_engine(p_engine);
      l_collect_id varchar2(4000) := trim(p_collect_id);
      l_status     collect_run.status%type;
   begin
      select max(status) into l_status
        from collect_run
       where engine = l_engine and collect_id = l_collect_id;
      return l_status;
   end run_status;

   function current_run ( p_engine varchar2 ) return varchar2 is
      l_engine     varchar2(16) := norm_engine(p_engine);
      l_collect_id varchar2(32);
   begin
      select max(collect_id) into l_collect_id
        from collect_run
       where engine = l_engine and status = 'LOADED';
      return l_collect_id;
   end current_run;

   function previous_valid_run ( p_engine varchar2 ) return varchar2 is
      l_engine     varchar2(16) := norm_engine(p_engine);
      l_current    date;
      l_collect_id varchar2(32);
   begin
      select max(coalesce(started_at, collect_id_time(collect_id), loaded_at))
        into l_current
        from collect_run
       where engine = l_engine and status = 'LOADED';

      select max(collect_id) keep ( dense_rank last order by run_time, collect_run_id )
        into l_collect_id
        from ( select collect_id, collect_run_id,
                      coalesce(started_at, collect_id_time(collect_id), loaded_at) run_time
                 from collect_run
                where engine = l_engine and status = 'SUPERSEDED' )
       where l_current is null or run_time < l_current;
      return l_collect_id;
   end previous_valid_run;

end pkg_dbinv_collect_run;
/
