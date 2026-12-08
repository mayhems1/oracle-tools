#!/bin/bash
# Index leaf blocks density by key range: rows / bytes per leaf block and % free space per bucket of the key.
# Finds index parts that are almost empty after mass deletes (rebuild / coalesce candidates).
# Read-only, no ANALYZE ... VALIDATE STRUCTURE (it locks the table): one index fast full scan, rows grouped by
# leaf block with sys_op_lbid. Heavy on a big index: use sample < 100 (% of blocks).
# sample < 100: rows / bytes per block come from the sampled blocks as is (each sampled block is read whole).
# Limits: index in the same schema as the table; partitioned index — % free is empty (block size from
# dba_indexes.tablespace_name); function-based index (SYS_NC... columns) is not supported; composite key with
# some columns NULL is not counted (all columns IS NOT NULL is needed for index fast full scan).
# Based on index_fragmentation.sql by Franck Pachot (blog.dbi-services.com); fixed: hints were /* not /*+,
# sample scaled rows by 100/p but not blocks (density overestimated).
# Usage: diag_index_fragmentation.sh <OWNER> <TABLE> <INDEX> [buckets=10] [sample=100]

# Load Oracle env for non-login shells (e.g. ssh host 'script')
[ -z "$ORACLE_SID" ] && [ -f "$HOME/.bash_profile" ] && . "$HOME/.bash_profile" > /dev/null 2>&1

if [ "$#" -lt 3 ]; then
  echo "Error: OWNER, TABLE and INDEX are not defined. Usage: $(basename "$0") <OWNER> <TABLE> <INDEX> [buckets=10] [sample=100]"
  exit 1
fi
OWNER=$(echo "$1" | tr '[:lower:]' '[:upper:]')
TABLE=$(echo "$2" | tr '[:lower:]' '[:upper:]')
INDEX=$(echo "$3" | tr '[:lower:]' '[:upper:]')
BUCKETS=${4:-10}
SAMPLE=${5:-100}
if ! [[ "$OWNER" =~ ^[A-Z0-9_\$#]+$ && "$TABLE" =~ ^[A-Z0-9_\$#]+$ && "$INDEX" =~ ^[A-Z0-9_\$#]+$ ]]; then
  echo "Error: invalid OWNER, TABLE or INDEX name."
  exit 1
fi
if ! [[ "$BUCKETS" =~ ^[1-9][0-9]{0,3}$ ]] || (( 10#$BUCKETS > 1000 )); then
  echo "Error: buckets must be 1..1000."
  exit 1
fi
if ! [[ "$SAMPLE" =~ ^[1-9][0-9]{0,2}$ ]] || (( 10#$SAMPLE > 100 )); then
  echo "Error: sample must be 1..100 (% of blocks)."
  exit 1
fi

sqlplus -S -L / as sysdba << EOF
WHENEVER SQLERROR EXIT FAILURE
SET LINESIZE 300
SET PAGESIZE 1000
SET FEEDBACK OFF
SET VERIFY OFF
SET DEFINE OFF
SET SERVEROUTPUT ON SIZE UNLIMITED

COLUMN "free" FORMAT A5

VARIABLE c REFCURSOR

DECLARE
  v_owner  dba_indexes.owner%TYPE := '$OWNER';
  v_table  dba_indexes.table_name%TYPE := '$TABLE';
  v_index  dba_indexes.index_name%TYPE := '$INDEX';
  v_oid    dba_objects.object_id%TYPE;
  hsz      VARCHAR2(2000);
  n        NUMBER := $BUCKETS;
  p        NUMBER := $SAMPLE;
  s        VARCHAR2(32767) := '';
  k_min    VARCHAR2(32767);
  k_max    VARCHAR2(32767);
  k_lst    VARCHAR2(32767);
  k_nul    VARCHAR2(32767);
  k_vsz    VARCHAR2(32767);
  col      VARCHAR2(200);
  p_sam    VARCHAR2(2000) := '';
  CURSOR cols IS
    SELECT ic.column_name, ic.column_position,
           CASE WHEN tc.data_type IN ('VARCHAR2', 'RAW') THEN 3 ELSE 1 END length_bytes
    FROM   dba_ind_columns ic
    JOIN   dba_tab_columns tc
           ON (tc.owner = ic.table_owner AND tc.table_name = ic.table_name AND tc.column_name = ic.column_name)
    WHERE  ic.index_owner = v_owner AND ic.table_owner = v_owner AND ic.table_name = v_table AND ic.index_name = v_index
    ORDER  BY ic.column_position;
  PROCEDURE add(l IN VARCHAR2, ind NUMBER DEFAULT 0) IS
  BEGIN
    s := s || chr(10) || rpad(' ', ind) || l;
  END;
BEGIN
  SELECT object_id INTO v_oid FROM dba_objects
  WHERE  object_type = 'INDEX' AND owner = v_owner AND object_name = v_index;
  /* Note:10640.1: block header size = fixed header (113 bytes) + variable transaction header (23*initrans) */
  SELECT nvl(to_char(block_size - 113 - ini_trans * 23), 'null') INTO hsz
  FROM   dba_indexes LEFT OUTER JOIN dba_tablespaces USING (tablespace_name)
  WHERE  owner = v_owner AND index_name = v_index;
  FOR c IN cols LOOP
    IF c.column_position > 1 THEN
      k_lst := k_lst || ','; k_min := k_min || ','; k_max := k_max || ','; k_nul := k_nul || ' and '; k_vsz := k_vsz || '+';
    END IF;
    col := '"' || c.column_name || '"';
    k_lst := k_lst || col;
    k_nul := k_nul || col || ' is not null';
    k_min := k_min || 'min(' || col || ') ' || col;
    k_max := k_max || 'max(' || col || ') ' || col;
    k_vsz := k_vsz || 'nvl(vsize(' || col || '),1)+' || c.length_bytes;
  END LOOP;
  IF k_lst IS NULL THEN
    raise_application_error(-20001, 'Index columns not found: ' || v_owner || '.' || v_index || ' on table ' || v_table);
  END IF;
  IF p != 100 THEN p_sam := 'sample block(' || p || ')'; END IF;
  add('with leaf_blocks as (', 0);
  add('select /*+ cursor_sharing_exact dynamic_sampling(0) no_monitoring', 1);
  add(' no_expand index_ffs(' || v_table || ',' || v_index || ') noparallel_index(' || v_table || ',' || v_index || ') */', 10);
  add(k_min || ',count(rowid) num_rows', 1);
  add(',sum(1+vsize(rowid)+' || k_vsz || ') vsize', 1);
  add('from ' || v_owner || '.' || v_table || ' ' || p_sam || ' ' || v_table, 1);
  add('where ' || k_nul, 1);
  add('group by sys_op_lbid(' || v_oid || ',''L'',rowid)', 1);
  add('),keys as (', 0);
  add('select ntile(' || n || ') over (order by ' || k_lst || ') bucket,', 1);
  add(k_min || ',', 2);
  add('count(*) leaf_blocks, count(*)*' || hsz || ' tsize,', 2);
  add('sum(num_rows) num_rows,sum(vsize) vsize', 2);
  add('from leaf_blocks group by ' || k_lst, 1);
  add(')', 0);
  add('select ' || k_min || ',''->'' "->",' || k_max || ',round(sum(num_rows)/sum(leaf_blocks)) "rows/block"', 0);
  add(',round(sum(vsize)/sum(leaf_blocks)) "bytes/block",', 1);
  add('case when sum(vsize)<=sum(tsize) then 100*round(1- sum(vsize) / (sum(tsize)),2) else null end "%free space",', 1);
  add(' sum(leaf_blocks) "blocks",');
  add('substr(rpad(''o'',5*round(1- sum(vsize) / (sum(tsize)),2),''o''),1,5) "free"', 1);
  add('from keys group by bucket order by bucket', 0);
  BEGIN
    OPEN :c FOR s;
  EXCEPTION WHEN OTHERS THEN
    dbms_output.put_line(s);
    RAISE;
  END;
END;
/

PRINT c

EXIT
EOF
