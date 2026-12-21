-- ============================================================================
-- R__pkg_dbinv_collect_run.sql
-- ----------------------------------------------------------------------------
-- pkg_dbinv_collect_run: the only writer of collect_run, the journal of the
-- collect runs (ticket #24, table in V__011). The scripts of the collect server
-- call it; none of them writes an UPDATE of its own.
--
-- A run is one pass of one engine on the collect server, identified by its
-- collect_id (COLL_ID_YYYYMMDD_HH24MISS, fixed once by get_info_<engine>_all.sh).
-- Statuses:
--   LOADED      the current run of the engine: its data is in the staging.
--               At most one per engine.
--   SUPERSEDED  replaced by a run loaded after it; still valid, can be reloaded.
--   RETIRED     withdrawn as incorrect, with who, when and why; never reloaded.
--
-- Nothing here commits: the caller does (the loaders commit the staging and
-- the journal together, so a failed load leaves both as they were).
--
-- Withdrawing the current run (the order rollback_collect.sh follows):
--   1. l_prev := previous_valid_run(engine)   -- or a chosen SUPERSEDED run
--   2. reload the archive of l_prev           -- load_info_<engine>.sh calls
--                                             -- register_from_staging: l_prev
--                                             -- becomes LOADED, the bad run
--                                             -- SUPERSEDED
--   3. retire_run(engine, bad run, reason, who)
--   4. compute_info_all.sh                    -- replaces the snapshot (#23)
-- retire_run refuses the LOADED run: the journal never says a run is withdrawn
-- while its data is still the staging.
--
-- Error codes: -20801 unknown engine, -20802 collect_id missing, -20803 reload
-- of a RETIRED run, -20804 unknown run, -20805 run already RETIRED, -20806
-- reason missing, -20807 run is the current (LOADED) one, -20808 only valid
-- run of the engine.
-- ============================================================================

create or replace package pkg_dbinv_collect_run as

   -- Records a run just loaded into the staging: it becomes LOADED, and the
   -- previous LOADED run of the engine becomes SUPERSEDED. Loading the same
   -- collect_id again makes it LOADED again without a second row (loaded_at
   -- moves; a null metadata argument keeps the known value). A RETIRED run is
   -- refused (-20803). p_engine: ORACLE, MSSQL or POSTGRES (case-insensitive).
   procedure register_run (
      p_engine       varchar2,
      p_collect_id   varchar2,
      p_started_at   date   default null,
      p_ended_at     date   default null,
      p_target_count number default null,
      p_failed_count number default null
   );

   -- What the loaders call after their LOADs: reads the run metadata from
   -- <engine>_collect_run and registers the run. Without metadata (an archive
   -- older than #24), or when the metadata names another collect_id than the
   -- data, the run is registered with the collect_id read in the engine's
   -- inventory staging (<engine>_hosts) and nothing else. Returns the
   -- collect_id registered, or null when the staging holds none (nothing is
   -- registered then). Reports what it did through dbms_output.
   function register_from_staging ( p_engine varchar2 ) return varchar2;

   -- Withdraws a run: RETIRED, with when (sysdate), who and why. p_reason is
   -- mandatory. p_retired_by defaults to the OS user of the session. Refuses
   -- the LOADED run (reload another one first, see above) and the only valid
   -- run of the engine.
   procedure retire_run (
      p_engine     varchar2,
      p_collect_id varchar2,
      p_reason     varchar2,
      p_retired_by varchar2 default null
   );

   -- The status of a run in the journal (LOADED, SUPERSEDED or RETIRED), or
   -- null when the journal does not know it. Read only. The loaders call it
   -- BEFORE their TRUNCATE, to refuse a RETIRED run while the staging is
   -- still intact (register_run's -20803 comes after the TRUNCATE, which a
   -- rollback does not undo).
   function run_status ( p_engine varchar2, p_collect_id varchar2 ) return varchar2;

   -- The LOADED run of the engine, or null.
   function current_run ( p_engine varchar2 ) return varchar2;

   -- The last valid run before the current one: the most recent SUPERSEDED
   -- run older than the LOADED run (neither RETIRED nor current), or null.
   -- "Older" compares the run times (started_at, else the time in the
   -- collect_id, else loaded_at). Without a LOADED run: the most recent
   -- SUPERSEDED run.
   function previous_valid_run ( p_engine varchar2 ) return varchar2;

   -- The time a collect_id carries: COLL_ID_YYYYMMDD_HH24MISS gives its date
   -- and time, COLL_ID_YYYYMMDD its date at midnight, anything else null.
   function collect_id_time ( p_collect_id varchar2 ) return date;

end pkg_dbinv_collect_run;
/
