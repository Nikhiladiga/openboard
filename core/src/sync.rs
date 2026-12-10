//! Two-way sync with a Turso (libSQL) database over its HTTP API, so the Mac and the iPhone share
//! one set of data.
//!
//! Every device keeps its own SQLite file and works offline. Triggers note each row that changes
//! in `sync_change` (which row, when, deleted or not). A sync first pulls the rows other devices
//! pushed since the last pull, then pushes this device's changed rows. The cloud database holds one
//! row per local row in `ob_row`, as JSON, with the time of its last change; the later change to a
//! row wins. Deleting a parent (a project, a lane) wins over a change to one of its children.
//!
//! The core has no HTTP client of its own: the app hands in a `SyncTransport` (URLSession on Apple
//! platforms), which also lets the tests run two stores against an in-memory stand-in for Turso.

use std::collections::HashMap;
use std::sync::MutexGuard;

use rusqlite::types::ValueRef;
use rusqlite::{Connection, OptionalExtension, params, params_from_iter};
use serde_json::{Map, Value, json};

use crate::db;
use crate::error::CoreError;

/// Bump when the triggers below change, so stores made by an older build get the new ones.
const TRACKING_VERSION: &str = "1";
const PULL_PAGE: usize = 500;
const PUSH_ROWS: usize = 200;
const PUSH_BYTES: usize = 400_000;
/// Rows that were in the store before tracking began: any real change is newer than this.
const SEED_TIME: i64 = 1;

/// A synced table: its name, the columns that identify a row (joined with `|` into `sync_change.pk`),
/// and columns that stay on the device.
struct Table {
    name: &'static str,
    key: &'static [&'static str],
    local_only: &'static [&'static str],
}

/// Parents before children.
const TABLES: [Table; 9] = [
    Table { name: "project", key: &["id"], local_only: &[] },
    Table { name: "lane", key: &["id"], local_only: &[] },
    Table { name: "label", key: &["id"], local_only: &[] },
    Table { name: "cycle", key: &["id"], local_only: &[] },
    Table { name: "module", key: &["id"], local_only: &[] },
    Table { name: "task", key: &["id"], local_only: &[] },
    Table { name: "task_label", key: &["task_id", "label_id"], local_only: &[] },
    Table { name: "pin", key: &["id"], local_only: &[] },
    // `seq` counts up on each device on its own, so history rows are known by `sync_uid` instead.
    Table { name: "task_change", key: &["sync_uid"], local_only: &["seq"] },
];

fn table_named(name: &str) -> Option<&'static Table> {
    TABLES.iter().find(|table| table.name == name)
}

/// What the app's HTTP client answered. `error` is set when the request never got an answer
/// (offline, timed out); `status` is then 0.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HttpReply {
    pub status: u16,
    pub body: String,
    pub error: String,
}

/// The app's HTTP client. `post` sends `body` as `application/json` to `url` with the header
/// `Authorization: Bearer <token>` and waits for the answer. It is called off the main thread.
#[uniffi::export(with_foreign)]
pub trait SyncTransport: Send + Sync {
    fn post(&self, url: String, token: String, body: String) -> HttpReply;
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SyncSettings {
    /// The database's URL as `https://…`; empty when sync is off.
    pub url: String,
    pub token: String,
    /// When the last sync finished without an error, in milliseconds since 1970.
    pub last_sync_at: Option<i64>,
    /// Why the last sync failed; empty after one that worked.
    pub last_error: String,
    /// Rows changed here and not pushed yet.
    pub pending: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, uniffi::Record)]
pub struct SyncSummary {
    /// Rows from other devices written to this store. Above zero, the app reloads.
    pub pulled: u32,
    pub pushed: u32,
}

// MARK: Tracking changes

const NOW_SQL: &str = "CAST((julianday('now') - 2440587.5) * 86400000 AS INTEGER)";

/// Adds the tracking tables and triggers to a store that lacks them. Runs on every open, after the
/// migrations, and outside `user_version` so the schema number stays the upstream one.
pub(crate) fn install(conn: &Connection) -> Result<(), CoreError> {
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS sync_change (
            tbl         TEXT NOT NULL,
            pk          TEXT NOT NULL,
            changed_at  INTEGER NOT NULL,
            deleted     INTEGER NOT NULL DEFAULT 0,
            dirty       INTEGER NOT NULL DEFAULT 1,
            fresh       INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (tbl, pk)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS sync_change_dirty ON sync_change (changed_at) WHERE dirty = 1;
        CREATE TABLE IF NOT EXISTS sync_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;",
    )?;
    // A sync that died while writing pulled rows rolls back, so this is only a safeguard.
    if meta(conn, "applying")?.as_deref() == Some("1") {
        set_meta(conn, "applying", "0")?;
    }
    let triggers: i64 = conn.query_row(
        "SELECT COUNT(*) FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'sync!_%' ESCAPE '!'",
        [],
        |row| row.get(0),
    )?;
    let expected = TABLES.len() as i64 * 3 + 1;
    if triggers == expected && meta(conn, "tracking")?.as_deref() == Some(TRACKING_VERSION) {
        return Ok(());
    }

    let transaction = conn.unchecked_transaction()?;
    if !columns(&transaction, "task_change")?.iter().any(|column| column == "sync_uid") {
        transaction.execute_batch("ALTER TABLE task_change ADD COLUMN sync_uid TEXT;")?;
    }
    transaction.execute_batch("CREATE UNIQUE INDEX IF NOT EXISTS sync_task_change_uid ON task_change (sync_uid);")?;
    let old: Vec<String> = transaction
        .prepare("SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'sync!_%' ESCAPE '!'")?
        .query_map([], |row| row.get(0))?
        .collect::<Result<_, _>>()?;
    for name in old {
        transaction.execute_batch(&format!("DROP TRIGGER \"{name}\";"))?;
    }
    transaction.execute_batch(
        "CREATE TRIGGER sync_task_change_uid AFTER INSERT ON task_change WHEN NEW.sync_uid IS NULL
         BEGIN
            UPDATE task_change SET sync_uid = lower(hex(randomblob(16))) WHERE seq = NEW.seq;
         END;
         UPDATE task_change SET sync_uid = lower(hex(randomblob(16))) WHERE sync_uid IS NULL;",
    )?;
    for table in &TABLES {
        let name = table.name;
        let tracking = "(SELECT value FROM sync_meta WHERE key = 'applying') IS NOT '1'";
        // `fresh` says the row was made (or made again) since the last push. A deletion on one device
        // wins over a later edit on another, but not over the row being made again.
        for (suffix, event, row, deleted, fresh) in [
            ("ai", "INSERT", "NEW", 0, "1"),
            ("au", "UPDATE", "NEW", 0, "sync_change.fresh"),
            ("ad", "DELETE", "OLD", 1, "0"),
        ] {
            let pk = pk_sql(table, &format!("{row}."));
            transaction.execute_batch(&format!(
                "CREATE TRIGGER sync_{name}_{suffix} AFTER {event} ON {name} WHEN {tracking} AND {pk} IS NOT NULL
                 BEGIN
                    INSERT INTO sync_change (tbl, pk, changed_at, deleted, dirty, fresh)
                    VALUES ('{name}', {pk}, {NOW_SQL}, {deleted}, 1, 1 - {deleted})
                    ON CONFLICT (tbl, pk) DO UPDATE SET
                        changed_at = max(excluded.changed_at, sync_change.changed_at + 1),
                        deleted = excluded.deleted, dirty = 1, fresh = {fresh};
                 END;"
            ))?;
        }
        // Rows from before tracking, or changed while another build had dropped the triggers.
        let pk = pk_sql(table, "");
        transaction.execute_batch(&format!(
            "INSERT OR IGNORE INTO sync_change (tbl, pk, changed_at, deleted, dirty, fresh)
             SELECT '{name}', {pk}, {SEED_TIME}, 0, 1, 1 FROM {name} WHERE {pk} IS NOT NULL;"
        ))?;
    }
    set_meta(&transaction, "tracking", TRACKING_VERSION)?;
    transaction.commit()?;
    Ok(())
}

/// The SQL that gives a row's `pk`, with `prefix` (`NEW.`, `OLD.`, or nothing) before each column.
fn pk_sql(table: &Table, prefix: &str) -> String {
    table.key.iter().map(|column| format!("{prefix}{column}")).collect::<Vec<_>>().join(" || '|' || ")
}

fn columns(conn: &Connection, table: &str) -> Result<Vec<String>, CoreError> {
    let names = conn
        .prepare(&format!("PRAGMA table_info({table})"))?
        .query_map([], |row| row.get::<_, String>(1))?
        .collect::<Result<_, _>>()?;
    Ok(names)
}

fn meta(conn: &Connection, key: &str) -> Result<Option<String>, CoreError> {
    Ok(conn.query_row("SELECT value FROM sync_meta WHERE key = ?1", [key], |row| row.get(0)).optional()?)
}

fn set_meta(conn: &Connection, key: &str, value: &str) -> Result<(), CoreError> {
    conn.execute(
        "INSERT INTO sync_meta (key, value) VALUES (?1, ?2) ON CONFLICT (key) DO UPDATE SET value = excluded.value",
        params![key, value],
    )?;
    Ok(())
}

fn meta_number(conn: &Connection, key: &str) -> Result<i64, CoreError> {
    Ok(meta(conn, key)?.and_then(|value| value.parse().ok()).unwrap_or(0))
}

// MARK: Settings

pub(crate) fn settings(conn: &Connection) -> Result<SyncSettings, CoreError> {
    Ok(SyncSettings {
        url: meta(conn, "url")?.unwrap_or_default(),
        token: meta(conn, "token")?.unwrap_or_default(),
        last_sync_at: meta(conn, "last_sync_at")?.and_then(|value| value.parse().ok()),
        last_error: meta(conn, "last_error")?.unwrap_or_default(),
        pending: conn.query_row("SELECT COUNT(*) FROM sync_change WHERE dirty = 1", [], |row| row.get(0))?,
    })
}

/// Saves the database URL and token. An empty URL turns sync off. A different database starts
/// from the beginning: everything here is pushed to it again.
pub(crate) fn set_settings(conn: &Connection, url: &str, token: &str) -> Result<SyncSettings, CoreError> {
    let url = normalized_url(url)?;
    let transaction = conn.unchecked_transaction()?;
    if meta(&transaction, "url")?.unwrap_or_default() != url {
        start_over(&transaction)?;
        transaction.execute("DELETE FROM sync_meta WHERE key IN ('last_sync_at', 'last_error')", [])?;
    }
    set_meta(&transaction, "url", &url)?;
    set_meta(&transaction, "token", token.trim())?;
    transaction.commit()?;
    settings(conn)
}

/// Forgets what was pulled and marks every row as not pushed, for a new or emptied cloud database.
fn start_over(conn: &Connection) -> Result<(), CoreError> {
    set_meta(conn, "cursor", "0")?;
    conn.execute("UPDATE sync_change SET dirty = 1, fresh = 1 - deleted", [])?;
    Ok(())
}

/// `libsql://name-org.turso.io` (what the Turso dashboard shows) becomes `https://name-org.turso.io`.
fn normalized_url(url: &str) -> Result<String, CoreError> {
    let url = url.trim().trim_end_matches('/');
    if url.is_empty() {
        return Ok(String::new());
    }
    let (scheme, rest) = url.split_once("://").unwrap_or(("https", url));
    let rest = rest.strip_suffix("/v2/pipeline").unwrap_or(rest);
    let host = rest.split(['/', ':']).next().unwrap_or_default();
    let scheme = match scheme.to_ascii_lowercase().as_str() {
        "libsql" | "turso" | "https" | "wss" => "https",
        // `turso dev` serves plain HTTP on this machine.
        "http" | "ws" if host == "localhost" || host == "127.0.0.1" => "http",
        _ => return Err(CoreError::invalid("The database URL starts with libsql:// or https://.")),
    };
    if host.is_empty() || rest.contains(char::is_whitespace) {
        return Err(CoreError::invalid("That is not a database URL."));
    }
    Ok(format!("{scheme}://{rest}"))
}

// MARK: The cloud database

const REMOTE_SCHEMA: [&str; 5] = [
    "CREATE TABLE IF NOT EXISTS ob_row (
        tbl TEXT NOT NULL, pk TEXT NOT NULL, data TEXT, changed_at INTEGER NOT NULL,
        deleted INTEGER NOT NULL DEFAULT 0, rev INTEGER NOT NULL, fresh INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (tbl, pk))",
    "CREATE INDEX IF NOT EXISTS ob_row_by_rev ON ob_row (rev)",
    "CREATE TABLE IF NOT EXISTS ob_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)",
    // For reading the data in the Turso shell; the apps don't use these.
    "CREATE VIEW IF NOT EXISTS ob_project AS
        SELECT pk AS id, json_extract(data, '$.key') AS key, json_extract(data, '$.name') AS name,
               json_extract(data, '$.archived') AS archived
        FROM ob_row WHERE tbl = 'project' AND deleted = 0",
    "CREATE VIEW IF NOT EXISTS ob_task AS
        SELECT pk AS id, json_extract(data, '$.project_id') AS project_id, json_extract(data, '$.number') AS number,
               json_extract(data, '$.title') AS title, json_extract(data, '$.status') AS status,
               json_extract(data, '$.priority') AS priority, json_extract(data, '$.due_date') AS due_date,
               json_extract(data, '$.notes') AS notes, json_extract(data, '$.archived_at') AS archived_at
        FROM ob_row WHERE tbl = 'task' AND deleted = 0",
];

const SELECT_SCHEMA: &str = "SELECT coalesce(max(CAST(value AS INTEGER)), 0) FROM ob_meta WHERE key = 'schema'";
const SELECT_LATEST: &str = "SELECT coalesce(max(rev), 0) FROM ob_row";
const SELECT_PAGE: &str = "SELECT tbl, pk, data, changed_at, deleted, rev, fresh FROM ob_row
     WHERE rev > ?1 OR (rev = ?1 AND (tbl > ?2 OR (tbl = ?2 AND pk > ?3)))
     ORDER BY rev, tbl, pk LIMIT ?4";
/// One statement, so a push is all or nothing and gets one `rev`, above every earlier one. A row
/// changed later by another device stays as it is, and so does a deleted row unless this device
/// made it again.
const PUSH: &str = "WITH next (rev) AS MATERIALIZED (SELECT coalesce(max(rev), 0) + 1 FROM ob_row)
     INSERT INTO ob_row (tbl, pk, data, changed_at, deleted, fresh, rev)
     SELECT json_extract(j.value, '$[0]'), json_extract(j.value, '$[1]'), json_extract(j.value, '$[2]'),
            json_extract(j.value, '$[3]'), json_extract(j.value, '$[4]'), json_extract(j.value, '$[5]'), next.rev
     FROM json_each(?1) AS j, next WHERE true
     ON CONFLICT (tbl, pk) DO UPDATE SET
        data = excluded.data, changed_at = excluded.changed_at, deleted = excluded.deleted,
        fresh = excluded.fresh, rev = excluded.rev
     WHERE excluded.changed_at > ob_row.changed_at
       AND (ob_row.deleted = 0 OR excluded.deleted = 1 OR excluded.fresh = 1)";
const PUSH_SCHEMA: &str = "INSERT INTO ob_meta (key, value) VALUES ('schema', ?1)
     ON CONFLICT (key) DO UPDATE SET value = excluded.value WHERE CAST(excluded.value AS INTEGER) > CAST(value AS INTEGER)";

struct Remote<'a> {
    transport: &'a dyn SyncTransport,
    endpoint: String,
    token: String,
}

struct Answer {
    rows: Vec<Vec<Value>>,
    affected: u64,
}

impl Remote<'_> {
    /// Runs the statements in one request and gives one answer per statement.
    fn run(&self, statements: Vec<(&str, Vec<Value>)>) -> Result<Vec<Answer>, CoreError> {
        let count = statements.len();
        let mut requests: Vec<Value> = statements
            .into_iter()
            .map(|(sql, args)| {
                let args: Vec<Value> = args.iter().map(hrana_value).collect();
                json!({ "type": "execute", "stmt": { "sql": sql, "args": args } })
            })
            .collect();
        requests.push(json!({ "type": "close" }));
        let body = json!({ "requests": requests }).to_string();
        let reply = self.transport.post(self.endpoint.clone(), self.token.clone(), body);
        if !reply.error.is_empty() {
            return Err(failed(format!("Couldn't reach the database: {}", reply.error)));
        }
        let parsed: Option<Value> = serde_json::from_str(&reply.body).ok();
        if reply.status == 401 || reply.status == 403 {
            return Err(failed("The database refused the token. Check it in Settings.".into()));
        }
        if reply.status != 200 {
            let detail = parsed
                .as_ref()
                .and_then(|value| value.get("error").or_else(|| value.get("message")))
                .map(|value| value.as_str().map(str::to_string).unwrap_or_else(|| value.to_string()))
                .unwrap_or_else(|| reply.body.chars().take(200).collect());
            return Err(failed(format!("The database answered {}: {detail}", reply.status)));
        }
        let results =
            parsed.as_ref().and_then(|value| value.get("results")).and_then(Value::as_array).ok_or_else(|| {
                failed("The database's answer wasn't understood. Is the URL a Turso database?".into())
            })?;
        let mut answers = Vec::with_capacity(count);
        for result in results.iter().take(count) {
            if result.get("type").and_then(Value::as_str) != Some("ok") {
                let message = result.pointer("/error/message").and_then(Value::as_str).unwrap_or("unknown error");
                return Err(failed(format!("The database reported: {message}")));
            }
            let result = result.pointer("/response/result");
            let rows = result
                .and_then(|result| result.get("rows"))
                .and_then(Value::as_array)
                .map(|rows| {
                    rows.iter()
                        .map(|row| {
                            row.as_array().map(|cells| cells.iter().map(plain_value).collect()).unwrap_or_default()
                        })
                        .collect()
                })
                .unwrap_or_default();
            let affected =
                result.and_then(|result| result.get("affected_row_count")).and_then(Value::as_u64).unwrap_or(0);
            answers.push(Answer { rows, affected });
        }
        if answers.len() != count {
            return Err(failed("The database's answer was cut short.".into()));
        }
        Ok(answers)
    }
}

fn failed(message: String) -> CoreError {
    CoreError::Storage { message }
}

/// A value as Turso's HTTP API wants it: typed, with integers as strings.
fn hrana_value(value: &Value) -> Value {
    match value {
        Value::Null => json!({ "type": "null" }),
        Value::Bool(flag) => json!({ "type": "integer", "value": i64::from(*flag).to_string() }),
        Value::Number(number) if number.is_i64() || number.is_u64() => {
            json!({ "type": "integer", "value": number.to_string() })
        }
        Value::Number(number) => json!({ "type": "float", "value": number }),
        Value::String(text) => json!({ "type": "text", "value": text }),
        other => json!({ "type": "text", "value": other.to_string() }),
    }
}

/// The other way: `{"type": "integer", "value": "12"}` becomes `12`.
fn plain_value(cell: &Value) -> Value {
    let value = cell.get("value");
    match cell.get("type").and_then(Value::as_str) {
        Some("integer") => value
            .and_then(|value| value.as_i64().or_else(|| value.as_str().and_then(|text| text.parse().ok())))
            .map(Value::from)
            .unwrap_or(Value::Null),
        Some("float") => value.cloned().unwrap_or(Value::Null),
        Some("text") => value.cloned().unwrap_or(Value::Null),
        _ => Value::Null,
    }
}

// MARK: A sync

struct RemoteRow {
    tbl: String,
    pk: String,
    data: Option<String>,
    changed_at: i64,
    deleted: bool,
    rev: i64,
    /// The row was made, not just edited, by the device that pushed it.
    fresh: bool,
}

impl RemoteRow {
    fn from_cells(cells: &[Value]) -> Option<Self> {
        Some(Self {
            tbl: cells.first()?.as_str()?.to_string(),
            pk: cells.get(1)?.as_str()?.to_string(),
            data: cells.get(2)?.as_str().map(str::to_string),
            changed_at: cells.get(3)?.as_i64()?,
            deleted: cells.get(4)?.as_i64()? != 0,
            rev: cells.get(5)?.as_i64()?,
            fresh: cells.get(6).and_then(Value::as_i64).unwrap_or(0) != 0,
        })
    }
}

struct Outgoing {
    tbl: String,
    pk: String,
    changed_at: i64,
    deleted: bool,
    fresh: bool,
    data: Option<String>,
}

/// Pulls, then pushes. `lock` gives the store's connection; it is held only while reading or
/// writing the local file, never during a request, so the app stays responsive on a slow network.
pub(crate) fn run<'a>(
    lock: &dyn Fn() -> MutexGuard<'a, Connection>,
    transport: &dyn SyncTransport,
) -> Result<SyncSummary, CoreError> {
    let result = pull_and_push(lock, transport);
    let conn = lock();
    match &result {
        Ok(_) => {
            set_meta(&conn, "last_sync_at", &db::now_millis().to_string())?;
            set_meta(&conn, "last_error", "")?;
        }
        Err(error) => set_meta(&conn, "last_error", &error.to_string())?,
    }
    result
}

fn pull_and_push<'a>(
    lock: &dyn Fn() -> MutexGuard<'a, Connection>,
    transport: &dyn SyncTransport,
) -> Result<SyncSummary, CoreError> {
    let (remote, schema, mut cursor) = {
        let conn = lock();
        let url = meta(&conn, "url")?.unwrap_or_default();
        if url.is_empty() {
            return Err(CoreError::invalid("Sync is off. Add your Turso database in Settings."));
        }
        let remote = Remote {
            transport,
            endpoint: format!("{url}/v2/pipeline"),
            token: meta(&conn, "token")?.unwrap_or_default(),
        };
        let schema: i64 = conn.query_row("PRAGMA user_version", [], |row| row.get(0))?;
        (remote, schema, meta_number(&conn, "cursor")?)
    };
    let mut summary = SyncSummary::default();

    // Pull. The first request also makes the tables in a new database.
    // The place in (rev, tbl, pk) order to read on from: past every row of the last rev pulled.
    let past_rev = |rev: i64| (rev, String::from("\u{10ffff}"), String::new());
    let mut after = past_rev(cursor);
    let mut first = true;
    loop {
        let page_args = vec![json!(after.0), json!(after.1), json!(after.2), json!(PULL_PAGE)];
        let mut statements: Vec<(&str, Vec<Value>)> = Vec::new();
        if first {
            statements.extend(REMOTE_SCHEMA.iter().map(|sql| (*sql, Vec::new())));
            statements.push((SELECT_SCHEMA, Vec::new()));
            statements.push((SELECT_LATEST, Vec::new()));
        }
        statements.push((SELECT_PAGE, page_args));
        let mut answers = remote.run(statements)?;
        let page = answers.pop().map(|answer| answer.rows).unwrap_or_default();
        if first {
            first = false;
            let number = |answer: Option<Answer>| answer.and_then(|a| a.rows.first()?.first()?.as_i64()).unwrap_or(0);
            let latest = number(answers.pop());
            let remote_schema = number(answers.pop());
            if remote_schema > schema {
                return Err(failed(
                    "The cloud copy was written by a newer OpenBoard. Update the app on this device to sync.".into(),
                ));
            }
            if latest < cursor {
                // The database was emptied or replaced by another: push everything to it again.
                start_over(&lock())?;
                cursor = 0;
                after = past_rev(0);
                continue;
            }
        }
        let rows: Vec<RemoteRow> = page.iter().filter_map(|cells| RemoteRow::from_cells(cells)).collect();
        let full = page.len() >= PULL_PAGE;
        let Some(last) = rows.last() else { break };
        // A full page may end in the middle of one push, so the saved place stays before it.
        cursor = if full { cursor.max(last.rev - 1) } else { last.rev };
        after = (last.rev, last.tbl.clone(), last.pk.clone());
        summary.pulled += apply(&mut lock(), &rows, cursor)?;
        if !full {
            break;
        }
    }

    // Push.
    for _ in 0..10_000 {
        let outgoing = outgoing(&lock())?;
        if outgoing.is_empty() {
            break;
        }
        let payload: Vec<Value> = outgoing
            .iter()
            .map(|row| json!([row.tbl, row.pk, row.data, row.changed_at, i64::from(row.deleted), i64::from(row.fresh)]))
            .collect();
        let answers = remote.run(vec![
            (PUSH, vec![json!(Value::Array(payload).to_string())]),
            (PUSH_SCHEMA, vec![json!(schema.to_string())]),
            (SELECT_LATEST, Vec::new()),
        ])?;
        let accepted = answers[0].affected;
        let latest = answers[2].rows.first().and_then(|row| row.first()).and_then(Value::as_i64).unwrap_or(0);
        // Every row went in and nobody else pushed in between: the next pull can skip our own push.
        if accepted == outgoing.len() as u64 && latest == cursor + 1 {
            cursor = latest;
        }
        let mut conn = lock();
        let transaction = conn.transaction()?;
        {
            let mut clean = transaction.prepare(
                "UPDATE sync_change SET dirty = 0, fresh = 0, deleted = ?4 WHERE tbl = ?1 AND pk = ?2 AND changed_at = ?3",
            )?;
            for row in &outgoing {
                clean.execute(params![row.tbl, row.pk, row.changed_at, row.deleted])?;
            }
        }
        set_meta(&transaction, "cursor", &cursor.to_string())?;
        transaction.commit()?;
        summary.pushed += outgoing.len() as u32;
    }
    Ok(summary)
}

/// The next batch of rows changed here, oldest change first, each with its row as JSON.
fn outgoing(conn: &Connection) -> Result<Vec<Outgoing>, CoreError> {
    let changes: Vec<(String, String, i64, bool, bool)> = conn
        .prepare(
            "SELECT tbl, pk, changed_at, deleted, fresh FROM sync_change WHERE dirty = 1
             ORDER BY changed_at, tbl, pk LIMIT ?1",
        )?
        .query_map([PUSH_ROWS as i64], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?, row.get(4)?)))?
        .collect::<Result<_, _>>()?;
    let mut batch = Vec::with_capacity(changes.len());
    let mut bytes = 0;
    for (tbl, pk, changed_at, deleted, fresh) in changes {
        let data = match table_named(&tbl) {
            Some(table) if !deleted => row_json(conn, table, &pk)?,
            _ => None,
        };
        bytes += data.as_ref().map_or(0, String::len) + pk.len() + 64;
        // A row that is gone without its trigger having said so (an unknown table, a cascade) is a deletion.
        batch.push(Outgoing { tbl, pk, changed_at, deleted: data.is_none(), fresh: fresh && data.is_some(), data });
        if bytes >= PUSH_BYTES {
            break;
        }
    }
    Ok(batch)
}

fn key_values<'a>(table: &Table, pk: &'a str) -> Option<Vec<&'a str>> {
    let parts: Vec<&str> = if table.key.len() == 1 { vec![pk] } else { pk.split('|').collect() };
    (parts.len() == table.key.len()).then_some(parts)
}

fn key_filter(table: &Table) -> String {
    table
        .key
        .iter()
        .enumerate()
        .map(|(index, column)| format!("{column} = ?{}", index + 1))
        .collect::<Vec<_>>()
        .join(" AND ")
}

fn row_json(conn: &Connection, table: &Table, pk: &str) -> Result<Option<String>, CoreError> {
    let Some(key) = key_values(table, pk) else { return Ok(None) };
    let mut statement = conn.prepare_cached(&format!("SELECT * FROM {} WHERE {}", table.name, key_filter(table)))?;
    let names: Vec<String> = statement.column_names().map(str::to_string).collect();
    let mut rows = statement.query(params_from_iter(key))?;
    let Some(row) = rows.next()? else { return Ok(None) };
    let mut object = Map::new();
    for (index, name) in names.iter().enumerate() {
        if table.local_only.contains(&name.as_str()) {
            continue;
        }
        let value = match row.get_ref(index)? {
            ValueRef::Null | ValueRef::Blob(_) => Value::Null,
            ValueRef::Integer(number) => Value::from(number),
            ValueRef::Real(number) => Value::from(number),
            ValueRef::Text(text) => Value::from(String::from_utf8_lossy(text).into_owned()),
        };
        object.insert(name.clone(), value);
    }
    Ok(Some(Value::Object(object).to_string()))
}

// MARK: Writing pulled rows

/// Writes one page of pulled rows and saves how far the pull got, in one transaction. Returns how
/// many rows changed the store.
fn apply(conn: &mut Connection, rows: &[RemoteRow], cursor: i64) -> Result<u32, CoreError> {
    let transaction = conn.transaction()?;
    // Children may arrive before their parents; the references are checked at the end.
    transaction.execute_batch("PRAGMA defer_foreign_keys = ON;")?;
    set_meta(&transaction, "applying", "1")?;
    let mut known_columns: HashMap<&'static str, Vec<String>> = HashMap::new();
    let mut applied = 0;
    let mut deleted_any = false;
    for row in rows {
        let Some(table) = table_named(&row.tbl) else { continue };
        let local: Option<(i64, bool, bool, bool)> = transaction
            .prepare_cached("SELECT changed_at, dirty, deleted, fresh FROM sync_change WHERE tbl = ?1 AND pk = ?2")?
            .query_row(params![row.tbl, row.pk], |local| {
                Ok((local.get(0)?, local.get(1)?, local.get(2)?, local.get(3)?))
            })
            .optional()?;
        // Changed on both devices since the last sync.
        if let Some((changed_at, true, deleted, fresh)) = local {
            let ours_is_later = changed_at > row.changed_at;
            let keep_ours = match (deleted, row.deleted) {
                // Deleted here, edited there: the deletion wins, unless they made the row again later.
                (true, false) => {
                    let keep = ours_is_later || !row.fresh;
                    if keep && !ours_is_later {
                        // Later than their edit, so the cloud takes the deletion.
                        transaction.execute(
                            "UPDATE sync_change SET changed_at = ?3 + 1 WHERE tbl = ?1 AND pk = ?2",
                            params![row.tbl, row.pk, row.changed_at],
                        )?;
                    }
                    keep
                }
                // Edited here, deleted there: the same rule from the other side.
                (false, true) => ours_is_later && fresh,
                // Otherwise the later change wins.
                _ => ours_is_later,
            };
            if keep_ours {
                continue;
            }
        }
        let written = match (&row.data, row.deleted) {
            (Some(data), false) => {
                if !known_columns.contains_key(table.name) {
                    known_columns.insert(table.name, columns(&transaction, table.name)?);
                }
                write_row(&transaction, table, &known_columns[table.name], row, data)
            }
            _ => {
                deleted_any = true;
                delete_row(&transaction, table, &row.pk)
            }
        };
        // A row this store can't hold (a broken one, or a pin that lost to ours) is left out.
        if !matches!(written, Ok(true)) {
            continue;
        }
        transaction
            .prepare_cached(
                "INSERT INTO sync_change (tbl, pk, changed_at, deleted, dirty, fresh) VALUES (?1, ?2, ?3, ?4, 0, 0)
                 ON CONFLICT (tbl, pk) DO UPDATE SET
                    changed_at = excluded.changed_at, deleted = excluded.deleted, dirty = 0, fresh = 0",
            )?
            .execute(params![row.tbl, row.pk, row.changed_at, row.deleted])?;
        applied += 1;
    }
    set_meta(&transaction, "applying", "0")?;
    if applied > 0 {
        repair(&transaction, deleted_any)?;
    }
    set_meta(&transaction, "cursor", &cursor.to_string())?;
    transaction.commit()?;
    Ok(applied)
}

fn delete_row(conn: &Connection, table: &Table, pk: &str) -> Result<bool, CoreError> {
    let Some(key) = key_values(table, pk) else { return Ok(false) };
    conn.prepare_cached(&format!("DELETE FROM {} WHERE {}", table.name, key_filter(table)))?
        .execute(params_from_iter(key))?;
    Ok(true)
}

fn write_row(
    conn: &Connection,
    table: &Table,
    known: &[String],
    row: &RemoteRow,
    data: &str,
) -> Result<bool, CoreError> {
    let Ok(Value::Object(object)) = serde_json::from_str::<Value>(data) else { return Ok(false) };
    // The row must be the one its key says it is.
    let key: Vec<String> =
        table.key.iter().filter_map(|column| object.get(*column).and_then(Value::as_str).map(str::to_string)).collect();
    if key.len() != table.key.len() || key.join("|") != row.pk {
        return Ok(false);
    }
    if table.name == "pin" && !make_room_for_pin(conn, &object, row)? {
        return Ok(false);
    }
    // Only columns this build knows: a newer build's extra column is skipped, an older build's
    // missing one keeps its value here.
    let present: Vec<&String> = known
        .iter()
        .filter(|column| object.contains_key(column.as_str()) && !table.local_only.contains(&column.as_str()))
        .collect();
    let names = present.iter().map(|column| format!("\"{column}\"")).collect::<Vec<_>>().join(", ");
    let marks = (1..=present.len()).map(|index| format!("?{index}")).collect::<Vec<_>>().join(", ");
    let updates: Vec<String> = present
        .iter()
        .filter(|column| !table.key.contains(&column.as_str()))
        .map(|column| format!("\"{column}\" = excluded.\"{column}\""))
        .collect();
    let on_conflict =
        if updates.is_empty() { "NOTHING".to_string() } else { format!("UPDATE SET {}", updates.join(", ")) };
    let sql = format!(
        "INSERT INTO {} ({names}) VALUES ({marks}) ON CONFLICT ({}) DO {on_conflict}",
        table.name,
        table.key.join(", ")
    );
    let values = present.iter().map(|column| sql_value(&object[column.as_str()]));
    conn.prepare_cached(&sql)?.execute(params_from_iter(values))?;
    Ok(true)
}

fn sql_value(value: &Value) -> rusqlite::types::Value {
    use rusqlite::types::Value as Sql;
    match value {
        Value::Null => Sql::Null,
        Value::Bool(flag) => Sql::Integer(i64::from(*flag)),
        Value::Number(number) => match number.as_i64() {
            Some(integer) => Sql::Integer(integer),
            None => Sql::Real(number.as_f64().unwrap_or_default()),
        },
        Value::String(text) => Sql::Text(text.clone()),
        other => Sql::Text(other.to_string()),
    }
}

/// An item has one pin. Pinned on two devices at once, the pin with the smaller id stays on both.
/// Returns false when the pulled pin is the one to go.
fn make_room_for_pin(conn: &Connection, pin: &Map<String, Value>, row: &RemoteRow) -> Result<bool, CoreError> {
    let item = ["task_id", "cycle_id", "module_id"].iter().find_map(|column| pin.get(*column).and_then(Value::as_str));
    let Some(item) = item else { return Ok(false) };
    let ours: Option<String> = conn
        .query_row(
            "SELECT id FROM pin WHERE coalesce(task_id, cycle_id, module_id) = ?1 AND id != ?2",
            params![item, row.pk],
            |found| found.get(0),
        )
        .optional()?;
    let Some(ours) = ours else { return Ok(true) };
    let now = db::now_millis();
    let (loser, after) = if ours < row.pk { (row.pk.as_str(), row.changed_at) } else { (ours.as_str(), 0) };
    if loser == ours {
        conn.execute("DELETE FROM pin WHERE id = ?1", [&ours])?;
    }
    conn.execute(
        "INSERT INTO sync_change (tbl, pk, changed_at, deleted, dirty) VALUES ('pin', ?1, max(?2, ?3 + 1), 1, 1)
         ON CONFLICT (tbl, pk) DO UPDATE SET
            changed_at = max(excluded.changed_at, sync_change.changed_at + 1), deleted = 1, dirty = 1, fresh = 0",
        params![loser, now, after],
    )?;
    Ok(loser != row.pk)
}

/// Rows from two devices can disagree with each other in ways one device never allows. This puts
/// the store right again; the triggers are on, so each fix is pushed like any other change. Every
/// device makes the same fix from the same rows, so they settle.
fn repair(conn: &Connection, deleted_any: bool) -> Result<(), CoreError> {
    let now = db::now_millis();
    if deleted_any {
        // Deleting a pulled parent took its children with it, quietly. Note them as deleted, so the
        // deletion also wins over a change another device made to a child.
        for table in &TABLES {
            conn.execute(
                &format!(
                    "UPDATE sync_change SET deleted = 1, dirty = 1, fresh = 0, changed_at = max(?1, changed_at + 1)
                     WHERE tbl = '{name}' AND deleted = 0 AND pk NOT IN (SELECT {pk} FROM {name} WHERE {pk} IS NOT NULL)",
                    name = table.name,
                    pk = pk_sql(table, "")
                ),
                [now],
            )?;
        }
    }

    // A child whose parent is gone: delete it, or clear the reference where the schema says so.
    for _ in 0..8 {
        let orphans: Vec<(String, i64, i64)> = conn
            .prepare("PRAGMA foreign_key_check")?
            .query_map([], |row| Ok((row.get(0)?, row.get::<_, Option<i64>>(1)?.unwrap_or(-1), row.get(3)?)))?
            .collect::<Result<_, _>>()?;
        if orphans.is_empty() {
            break;
        }
        for (table, rowid, reference) in orphans {
            if table_named(&table).is_none() {
                continue;
            }
            let (column, on_delete): (String, String) = conn.query_row(
                &format!(
                    "SELECT \"from\", on_delete FROM pragma_foreign_key_list('{table}') WHERE id = ?1 AND seq = 0"
                ),
                [reference],
                |row| Ok((row.get(0)?, row.get(1)?)),
            )?;
            if on_delete.eq_ignore_ascii_case("SET NULL") {
                conn.execute(&format!("UPDATE {table} SET \"{column}\" = NULL WHERE rowid = ?1"), [rowid])?;
            } else {
                conn.execute(&format!("DELETE FROM {table} WHERE rowid = ?1"), [rowid])?;
            }
        }
    }

    // A task's status is its lane's.
    conn.execute(
        "UPDATE task SET
            completed_at = CASE WHEN (SELECT status FROM lane WHERE lane.id = task.lane_id) = 'done'
                                THEN coalesce(completed_at, ?1) END,
            status = (SELECT status FROM lane WHERE lane.id = task.lane_id)
         WHERE status != (SELECT status FROM lane WHERE lane.id = task.lane_id)",
        [now],
    )?;

    // Two projects made with the same key on two devices: the one with the larger id takes a new key.
    let keys: Vec<String> = conn
        .prepare("SELECT key FROM project GROUP BY key HAVING COUNT(*) > 1")?
        .query_map([], |row| row.get(0))?
        .collect::<Result<_, _>>()?;
    for key in keys {
        let ids: Vec<String> = conn
            .prepare("SELECT id FROM project WHERE key = ?1 ORDER BY id")?
            .query_map([&key], |row| row.get(0))?
            .collect::<Result<_, _>>()?;
        for id in ids.iter().skip(1) {
            let free = db::unique_key(conn, &key, id)?;
            conn.execute("UPDATE project SET key = ?2 WHERE id = ?1", params![id, free])?;
        }
    }

    // The same for two tasks that took the same number in a project.
    conn.execute(
        "UPDATE project SET next_number = (SELECT MAX(number) + 1 FROM task WHERE project_id = project.id)
         WHERE next_number <= (SELECT COALESCE(MAX(number), 0) FROM task WHERE project_id = project.id)",
        [],
    )?;
    let numbers: Vec<(String, i64)> = conn
        .prepare("SELECT project_id, number FROM task GROUP BY project_id, number HAVING COUNT(*) > 1")?
        .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?
        .collect::<Result<_, _>>()?;
    for (project_id, number) in numbers {
        let ids: Vec<String> = conn
            .prepare("SELECT id FROM task WHERE project_id = ?1 AND number = ?2 ORDER BY id")?
            .query_map(params![project_id, number], |row| row.get(0))?
            .collect::<Result<_, _>>()?;
        for id in ids.iter().skip(1) {
            let free = db::take_task_number(conn, &project_id)?;
            conn.execute("UPDATE task SET number = ?2 WHERE id = ?1", params![id, free])?;
        }
    }
    Ok(())
}

#[cfg(test)]
pub(crate) mod tests;
