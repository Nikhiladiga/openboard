use std::sync::{Arc, Mutex};

use rusqlite::Connection;
use rusqlite::types::ValueRef;
use serde_json::{Value, json};

use super::{HttpReply, SyncTransport};
use crate::model::{PinKind, TaskStatus};
use crate::store::{IN_MEMORY, ProjectStore};
use crate::transfer::ImportMode;

/// Stands in for Turso: runs each request's statements on an in-memory SQLite database and answers
/// in the HTTP API's format.
pub(crate) struct FakeTurso {
    database: Mutex<Connection>,
    token: String,
    pub(crate) requests: Mutex<u32>,
    pub(crate) offline: Mutex<bool>,
}

impl FakeTurso {
    pub(crate) fn new() -> Arc<Self> {
        Arc::new(Self {
            database: Mutex::new(Connection::open_in_memory().unwrap()),
            token: "secret".into(),
            requests: Mutex::new(0),
            offline: Mutex::new(false),
        })
    }

    fn query<T: rusqlite::types::FromSql>(&self, sql: &str) -> T {
        self.database.lock().unwrap().query_row(sql, [], |row| row.get(0)).unwrap()
    }
}

impl SyncTransport for FakeTurso {
    fn post(&self, url: String, token: String, body: String) -> HttpReply {
        *self.requests.lock().unwrap() += 1;
        if *self.offline.lock().unwrap() {
            return HttpReply {
                status: 0,
                body: String::new(),
                error: "The Internet connection appears to be offline.".into(),
            };
        }
        assert_eq!(url, "https://board-me.turso.io/v2/pipeline");
        if token != self.token {
            return HttpReply { status: 401, body: r#"{"error":"Unauthorized"}"#.into(), error: String::new() };
        }
        let request: Value = serde_json::from_str(&body).unwrap();
        let database = self.database.lock().unwrap();
        let mut results = Vec::new();
        for step in request["requests"].as_array().unwrap() {
            if step["type"] == "close" {
                results.push(json!({ "type": "ok", "response": { "type": "close" } }));
                continue;
            }
            let args: Vec<rusqlite::types::Value> = step["stmt"]["args"]
                .as_array()
                .unwrap()
                .iter()
                .map(|arg| match arg["type"].as_str().unwrap() {
                    "null" => rusqlite::types::Value::Null,
                    "integer" => rusqlite::types::Value::Integer(arg["value"].as_str().unwrap().parse().unwrap()),
                    "float" => rusqlite::types::Value::Real(arg["value"].as_f64().unwrap()),
                    _ => rusqlite::types::Value::Text(arg["value"].as_str().unwrap().into()),
                })
                .collect();
            let outcome = (|| -> rusqlite::Result<Value> {
                let mut statement = database.prepare(step["stmt"]["sql"].as_str().unwrap())?;
                let width = statement.column_count();
                let mut rows = Vec::new();
                let mut found = statement.query(rusqlite::params_from_iter(args))?;
                while let Some(row) = found.next()? {
                    let cells: Vec<Value> = (0..width)
                        .map(|index| match row.get_ref(index).unwrap() {
                            ValueRef::Null => json!({ "type": "null" }),
                            ValueRef::Integer(number) => json!({ "type": "integer", "value": number.to_string() }),
                            ValueRef::Real(number) => json!({ "type": "float", "value": number }),
                            ValueRef::Text(text) => json!({ "type": "text", "value": String::from_utf8_lossy(text) }),
                            ValueRef::Blob(_) => json!({ "type": "null" }),
                        })
                        .collect();
                    rows.push(Value::Array(cells));
                }
                drop(found);
                drop(statement);
                let affected = if width == 0 { database.changes() } else { 0 };
                Ok(json!({ "cols": [], "rows": rows, "affected_row_count": affected, "last_insert_rowid": null }))
            })();
            results.push(match outcome {
                Ok(result) => json!({ "type": "ok", "response": { "type": "execute", "result": result } }),
                Err(error) => {
                    json!({ "type": "error", "error": { "message": error.to_string(), "code": "SQLITE_ERROR" } })
                }
            });
        }
        HttpReply {
            status: 200,
            body: json!({ "baton": null, "base_url": null, "results": results }).to_string(),
            error: String::new(),
        }
    }
}

fn device(cloud: &Arc<FakeTurso>) -> Arc<ProjectStore> {
    let store = ProjectStore::open(IN_MEMORY.into()).unwrap();
    store.set_sync_settings("libsql://board-me.turso.io".into(), "secret".into()).unwrap();
    assert_eq!(store.sync_settings().unwrap().url, "https://board-me.turso.io");
    let _ = cloud;
    store
}

fn sync(store: &ProjectStore, cloud: &Arc<FakeTurso>) -> super::SyncSummary {
    store.sync(cloud.clone()).unwrap()
}

/// Syncs both until neither has anything to send or receive.
fn settle(a: &ProjectStore, b: &ProjectStore, cloud: &Arc<FakeTurso>) {
    for _ in 0..8 {
        let moved = [sync(a, cloud), sync(b, cloud), sync(a, cloud), sync(b, cloud)];
        if moved[2] == super::SyncSummary::default() && moved[3] == super::SyncSummary::default() {
            assert_same(a, b);
            return;
        }
    }
    panic!("the two devices never settled");
}

/// Everything a device holds, in a form that is the same on two devices with the same data.
fn contents(store: &ProjectStore) -> Value {
    let mut export: Value = serde_json::from_str(&store.export_json().unwrap()).unwrap();
    export["exported_at"] = Value::Null;
    for (list, keys) in [
        ("projects", vec!["id"]),
        ("lanes", vec!["id"]),
        ("labels", vec!["id"]),
        ("cycles", vec!["id"]),
        ("modules", vec!["id"]),
        ("tasks", vec!["id"]),
        ("pins", vec!["id"]),
        ("history", vec!["task_id", "at", "field", "old_value", "new_value"]),
    ] {
        if let Some(items) = export[list].as_array_mut() {
            for item in items.iter_mut() {
                if let Some(labels) = item.get_mut("label_ids").and_then(Value::as_array_mut) {
                    labels.sort_by_key(|label| label.to_string());
                }
            }
            items.sort_by_key(|item| keys.iter().map(|key| item[*key].to_string()).collect::<Vec<_>>());
        }
    }
    export
}

fn assert_same(a: &ProjectStore, b: &ProjectStore) {
    let (left, right) = (contents(a), contents(b));
    assert_eq!(left, right, "the two devices differ");
}

fn first_lane(store: &ProjectStore, project_id: &str, status: TaskStatus) -> String {
    store.lanes(project_id.into()).unwrap().into_iter().find(|lane| lane.status == status).unwrap().id
}

/// Lets the clock move, so "later" is later even on a fast machine.
fn tick() {
    std::thread::sleep(std::time::Duration::from_millis(3));
}

#[test]
fn a_new_device_gets_everything() {
    let cloud = FakeTurso::new();
    let mac = device(&cloud);
    let project = mac.create_project("Website".into()).unwrap();
    let todo = first_lane(&mac, &project.id, TaskStatus::Todo);
    let task = mac.create_task(todo.clone(), "Fix the footer".into(), false).unwrap();
    let label = mac.create_label(project.id.clone(), "Bug".into(), "red".into()).unwrap();
    mac.set_task_labels(task.id.clone(), vec![label.id.clone()]).unwrap();
    let module = mac.create_module(project.id.clone(), "Launch".into(), String::new()).unwrap();
    mac.pin_item(PinKind::Module, module.id.clone()).unwrap();
    mac.archive_task(mac.create_task(todo, "Old idea".into(), false).unwrap().id).unwrap();

    let pushed = sync(&mac, &cloud);
    assert!(pushed.pushed > 0);
    assert_eq!(pushed.pulled, 0);
    assert_eq!(mac.sync_settings().unwrap().pending, 0);
    // Nothing changed since: one request, nothing moved.
    assert_eq!(sync(&mac, &cloud), super::SyncSummary::default());

    let phone = device(&cloud);
    let pulled = sync(&phone, &cloud);
    assert!(pulled.pulled > 0);
    assert_eq!(pulled.pushed, 0);
    assert_same(&mac, &phone);
    assert_eq!(phone.tasks(project.id.clone()).unwrap()[0].label_ids, vec![label.id]);
    assert_eq!(phone.task_history(task.id).unwrap().len(), 2);
    assert_eq!(phone.archived_tasks(project.id).unwrap().len(), 1);
    assert_eq!(cloud.query::<i64>("SELECT COUNT(*) FROM ob_task"), 2);
    assert_eq!(cloud.query::<String>("SELECT name FROM ob_project"), "Website");
}

#[test]
fn rows_from_before_tracking_are_pushed() {
    let cloud = FakeTurso::new();
    let mac = device(&cloud);
    {
        // A store written by a build without sync: no triggers, no notes of what changed.
        let conn = mac.connection();
        let triggers: Vec<String> = conn
            .prepare("SELECT name FROM sqlite_master WHERE type = 'trigger'")
            .unwrap()
            .query_map([], |row| row.get(0))
            .unwrap()
            .collect::<Result<_, _>>()
            .unwrap();
        for name in triggers {
            conn.execute_batch(&format!("DROP TRIGGER {name}")).unwrap();
        }
    }
    let project = mac.create_project("Old".into()).unwrap();
    mac.create_task(first_lane(&mac, &project.id, TaskStatus::Todo), "From before".into(), false).unwrap();
    assert_eq!(mac.sync_settings().unwrap().pending, 0);
    super::install(&mac.connection()).unwrap();
    assert!(mac.sync_settings().unwrap().pending > 0);

    let phone = device(&cloud);
    settle(&mac, &phone, &cloud);
    assert_eq!(phone.tasks(project.id).unwrap()[0].title, "From before");
}

#[test]
fn changes_go_both_ways() {
    let cloud = FakeTurso::new();
    let (mac, phone) = (device(&cloud), device(&cloud));
    let project = mac.create_project("Website".into()).unwrap();
    let todo = first_lane(&mac, &project.id, TaskStatus::Todo);
    let one = mac.create_task(todo.clone(), "One".into(), false).unwrap();
    settle(&mac, &phone, &cloud);

    // Different work items changed on each device: both changes stay.
    let two = phone.create_task(todo.clone(), "Two".into(), false).unwrap();
    let mut edited = one.clone();
    edited.notes = "Written on the Mac".into();
    mac.update_task(edited).unwrap();
    phone.set_task_status(two.id.clone(), TaskStatus::Done).unwrap();
    settle(&mac, &phone, &cloud);
    let tasks = mac.tasks(project.id.clone()).unwrap();
    assert_eq!(tasks.len(), 2);
    assert_eq!(
        phone.tasks(project.id.clone()).unwrap().iter().find(|task| task.id == one.id).unwrap().notes,
        "Written on the Mac"
    );
    assert_eq!(tasks.iter().find(|task| task.id == two.id).unwrap().status, TaskStatus::Done);

    // The same work item changed on both: the later change wins on both.
    let mut on_mac = mac.tasks(project.id.clone()).unwrap().into_iter().find(|task| task.id == one.id).unwrap();
    on_mac.title = "Mac title".into();
    mac.update_task(on_mac).unwrap();
    tick();
    let mut on_phone = phone.tasks(project.id.clone()).unwrap().into_iter().find(|task| task.id == one.id).unwrap();
    on_phone.title = "Phone title".into();
    phone.update_task(on_phone).unwrap();
    // The Mac syncs last, and still the phone's later change is the one kept.
    sync(&phone, &cloud);
    settle(&mac, &phone, &cloud);
    assert_eq!(mac.tasks(project.id).unwrap().iter().find(|task| task.id == one.id).unwrap().title, "Phone title");
}

#[test]
fn deletions_travel_and_win_over_changes_to_children() {
    let cloud = FakeTurso::new();
    let (mac, phone) = (device(&cloud), device(&cloud));
    let keep = mac.create_project("Keep".into()).unwrap();
    let gone = mac.create_project("Gone".into()).unwrap();
    let lane = first_lane(&mac, &gone.id, TaskStatus::Todo);
    let task = mac.create_task(lane.clone(), "In the doomed project".into(), false).unwrap();
    let kept = mac.create_task(first_lane(&mac, &keep.id, TaskStatus::Todo), "Stays".into(), false).unwrap();
    let module = mac.create_module(keep.id.clone(), "Module".into(), String::new()).unwrap();
    let mut in_module = kept.clone();
    in_module.module_id = Some(module.id.clone());
    mac.update_task(in_module).unwrap();
    settle(&mac, &phone, &cloud);

    mac.delete_project(gone.id.clone()).unwrap();
    mac.delete_module(module.id).unwrap();
    tick();
    // Meanwhile the phone, not knowing, edits a work item in that project and adds another.
    let mut edited = phone.tasks(gone.id.clone()).unwrap().into_iter().find(|item| item.id == task.id).unwrap();
    edited.title = "Edited after the delete".into();
    phone.update_task(edited).unwrap();
    phone.create_task(lane, "Added after the delete".into(), false).unwrap();
    settle(&mac, &phone, &cloud);

    for store in [&mac, &phone] {
        let projects = store.projects(true).unwrap();
        assert_eq!(projects.len(), 1);
        assert_eq!(projects[0].id, keep.id);
        let tasks = store.tasks(keep.id.clone()).unwrap();
        assert_eq!(tasks.len(), 1);
        assert_eq!(tasks[0].module_id, None);
        let leftovers: i64 = store
            .connection()
            .query_row("SELECT COUNT(*) FROM task WHERE project_id = ?1", [&gone.id], |row| row.get(0))
            .unwrap();
        assert_eq!(leftovers, 0);
    }
    // And a third device, starting from the cloud copy alone, sees the same.
    let tablet = device(&cloud);
    settle(&mac, &tablet, &cloud);
    assert_eq!(tablet.projects(true).unwrap().len(), 1);
    assert_same(&phone, &tablet);
}

#[test]
fn clashes_between_devices_are_put_right() {
    let cloud = FakeTurso::new();
    let (mac, phone) = (device(&cloud), device(&cloud));
    let project = mac.create_project("Website".into()).unwrap();
    let todo = first_lane(&mac, &project.id, TaskStatus::Todo);
    let pinned = mac.create_task(todo.clone(), "Pinned twice".into(), false).unwrap();
    settle(&mac, &phone, &cloud);

    // Offline, both make a work item (the same number), pin the same one, and make a project "Web…" (the same key).
    let from_mac = mac.create_task(todo.clone(), "From the Mac".into(), false).unwrap();
    let from_phone = phone.create_task(todo.clone(), "From the phone".into(), false).unwrap();
    assert_eq!(from_mac.number, from_phone.number);
    mac.pin_item(PinKind::Task, pinned.id.clone()).unwrap();
    phone.pin_item(PinKind::Task, pinned.id.clone()).unwrap();
    let mac_project = mac.create_project("Webshop".into()).unwrap();
    let phone_project = phone.create_project("Webinar".into()).unwrap();
    assert_eq!(mac_project.key, phone_project.key);
    settle(&mac, &phone, &cloud);

    let tasks = mac.tasks(project.id.clone()).unwrap();
    let mut numbers: Vec<i64> = tasks.iter().map(|task| task.number).collect();
    numbers.sort();
    assert_eq!(numbers, vec![1, 2, 3]);
    assert_eq!(mac.pins(project.id.clone()).unwrap().len(), 1);
    let mut keys: Vec<String> = mac.projects(true).unwrap().into_iter().map(|project| project.key).collect();
    keys.sort();
    keys.dedup();
    assert_eq!(keys.len(), 3);
    // The next work item gets a number nobody has.
    let next = phone.create_task(todo, "Next".into(), false).unwrap();
    assert_eq!(next.number, 4);
}

#[test]
fn a_lane_changed_on_one_device_keeps_task_statuses_right() {
    let cloud = FakeTurso::new();
    let (mac, phone) = (device(&cloud), device(&cloud));
    let project = mac.create_project("Website".into()).unwrap();
    let doing = first_lane(&mac, &project.id, TaskStatus::Doing);
    settle(&mac, &phone, &cloud);

    mac.set_lane_status(doing.clone(), TaskStatus::Done).unwrap();
    tick();
    let task = phone.create_task(doing, "Made while the lane was In Progress".into(), false).unwrap();
    settle(&mac, &phone, &cloud);
    for store in [&mac, &phone] {
        let synced = store.tasks(project.id.clone()).unwrap().into_iter().find(|item| item.id == task.id).unwrap();
        assert_eq!(synced.status, TaskStatus::Done);
        assert!(synced.completed_at.is_some());
    }
}

#[test]
fn an_import_that_replaces_everything_travels() {
    let cloud = FakeTurso::new();
    let (mac, phone) = (device(&cloud), device(&cloud));
    mac.create_project("Before".into()).unwrap();
    settle(&mac, &phone, &cloud);
    let sample = std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/../samples/sample-data.json")).unwrap();
    phone.import_json(sample, ImportMode::Replace).unwrap();
    settle(&mac, &phone, &cloud);
    assert!(mac.projects(true).unwrap().iter().all(|project| project.name != "Before"));
    assert!(mac.projects(true).unwrap().len() > 1);
    assert_eq!(cloud.query::<i64>("SELECT COUNT(*) FROM ob_project"), mac.projects(true).unwrap().len() as i64);
}

#[test]
fn many_rows_cross_in_pages() {
    let cloud = FakeTurso::new();
    let (mac, phone) = (device(&cloud), device(&cloud));
    let project = mac.create_project("Big".into()).unwrap();
    let todo = first_lane(&mac, &project.id, TaskStatus::Todo);
    for index in 0..(super::PULL_PAGE + 30) {
        mac.create_task(todo.clone(), format!("Task {index}"), false).unwrap();
    }
    settle(&mac, &phone, &cloud);
    assert_eq!(phone.tasks(project.id).unwrap().len(), super::PULL_PAGE + 30);
}

#[test]
fn failures_are_reported_and_nothing_is_lost() {
    let cloud = FakeTurso::new();
    let mac = device(&cloud);
    let project = mac.create_project("Website".into()).unwrap();

    *cloud.offline.lock().unwrap() = true;
    let error = mac.sync(cloud.clone()).unwrap_err().to_string();
    assert!(error.contains("offline"), "{error}");
    assert_eq!(mac.sync_settings().unwrap().last_error, error);
    assert!(mac.sync_settings().unwrap().pending > 0);
    *cloud.offline.lock().unwrap() = false;

    mac.set_sync_settings("libsql://board-me.turso.io".into(), "wrong".into()).unwrap();
    assert!(mac.sync(cloud.clone()).unwrap_err().to_string().contains("token"));
    mac.set_sync_settings("libsql://board-me.turso.io".into(), "secret".into()).unwrap();
    sync(&mac, &cloud);
    let settings = mac.sync_settings().unwrap();
    assert_eq!((settings.pending, settings.last_error.as_str()), (0, ""));
    assert!(settings.last_sync_at.is_some());

    // The cloud database is emptied: the next sync fills it again from this device.
    cloud.database.lock().unwrap().execute_batch("DELETE FROM ob_row").unwrap();
    sync(&mac, &cloud);
    let phone = device(&cloud);
    sync(&phone, &cloud);
    assert_eq!(phone.projects(true).unwrap()[0].id, project.id);

    // Sync turned off: an error that says so, and no request.
    mac.set_sync_settings(String::new(), String::new()).unwrap();
    let before = *cloud.requests.lock().unwrap();
    assert!(mac.sync(cloud.clone()).is_err());
    assert_eq!(*cloud.requests.lock().unwrap(), before);
}

#[test]
fn database_urls() {
    for (given, saved) in [
        ("libsql://board-me.turso.io", "https://board-me.turso.io"),
        (" https://board-me.aws-ap-south-1.turso.io/ ", "https://board-me.aws-ap-south-1.turso.io"),
        ("board-me.turso.io", "https://board-me.turso.io"),
        ("https://board-me.turso.io/v2/pipeline", "https://board-me.turso.io"),
        ("http://127.0.0.1:8080", "http://127.0.0.1:8080"),
        ("", ""),
    ] {
        assert_eq!(super::normalized_url(given).unwrap(), saved);
    }
    assert!(super::normalized_url("http://board-me.turso.io").is_err());
    assert!(super::normalized_url("ftp://board-me.turso.io").is_err());
}

#[test]
fn a_deletion_wins_over_an_edit_but_not_over_making_it_again() {
    let cloud = FakeTurso::new();
    let (mac, phone) = (device(&cloud), device(&cloud));
    let project = mac.create_project("Website".into()).unwrap();
    let todo = first_lane(&mac, &project.id, TaskStatus::Todo);
    let task = mac.create_task(todo.clone(), "Delete me".into(), false).unwrap();
    let label = mac.create_label(project.id.clone(), "Bug".into(), "red".into()).unwrap();
    mac.set_task_labels(task.id.clone(), vec![label.id.clone()]).unwrap();
    let other = mac.create_task(todo, "Keeps its label".into(), false).unwrap();
    mac.set_task_labels(other.id.clone(), vec![label.id.clone()]).unwrap();
    settle(&mac, &phone, &cloud);

    // Deleted on the phone; edited on the Mac afterwards, and the Mac syncs first.
    phone.delete_task(task.id.clone()).unwrap();
    phone.set_task_labels(other.id.clone(), vec![]).unwrap();
    tick();
    let mut edited = task.clone();
    edited.title = "Edited later".into();
    mac.update_task(edited).unwrap();
    // The label taken off on the phone is put back on the Mac: made again, so it stays.
    mac.set_task_labels(other.id.clone(), vec![]).unwrap();
    mac.set_task_labels(other.id.clone(), vec![label.id.clone()]).unwrap();
    sync(&mac, &cloud);
    settle(&phone, &mac, &cloud);
    for store in [&mac, &phone] {
        let tasks = store.tasks(project.id.clone()).unwrap();
        assert_eq!(tasks.len(), 1);
        assert_eq!(tasks[0].label_ids, vec![label.id.clone()]);
    }
}

/// A small repeatable random number source.
struct Dice(u64);

impl Dice {
    fn roll(&mut self, sides: usize) -> usize {
        self.0 = self.0.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        ((self.0 >> 33) as usize) % sides.max(1)
    }

    fn pick<'a, T>(&mut self, items: &'a [T]) -> Option<&'a T> {
        if items.is_empty() { None } else { items.get(self.roll(items.len())) }
    }
}

/// One random thing a person might do. Errors (the item was just deleted, say) are part of life.
fn act(store: &ProjectStore, dice: &mut Dice, step: usize) {
    let projects = store.projects(true).unwrap();
    let Some(project) = dice.pick(&projects).cloned() else {
        store.create_project(format!("Project {step}")).unwrap();
        return;
    };
    let lanes = store.lanes(project.id.clone()).unwrap();
    let tasks = store.tasks(project.id.clone()).unwrap();
    let labels = store.labels(project.id.clone()).unwrap();
    let modules = store.modules(project.id.clone()).unwrap();
    let lane = dice.pick(&lanes).map(|lane| lane.id.clone()).unwrap_or_default();
    let task = dice.pick(&tasks).cloned();
    match dice.roll(20) {
        0 => drop(store.create_project(format!("Web {step}"))),
        1 if projects.len() > 2 => drop(store.delete_project(project.id)),
        2 => drop(store.create_lane(project.id, format!("Lane {step}"), TaskStatus::Doing)),
        3 if lanes.len() > 4 => drop(store.delete_lane(lane, lanes[0].id.clone())),
        4 => drop(store.create_label(project.id, format!("Label {step}"), "blue".into())),
        5 => drop(dice.pick(&labels).map(|label| store.delete_label(label.id.clone()))),
        6 => drop(store.create_module(project.id, format!("Module {step}"), String::new())),
        7 => drop(dice.pick(&modules).map(|module| store.delete_module(module.id.clone()))),
        8 => drop(dice.pick(&modules).map(|module| store.pin_item(PinKind::Module, module.id.clone()))),
        9..=12 => drop(store.create_task(lane, format!("Task {step}"), dice.roll(2) == 0)),
        other => {
            let Some(mut task) = task else { return };
            match other {
                13 => drop(store.delete_task(task.id)),
                14 => drop(store.move_task(task.id, lane, dice.roll(4) as u32)),
                15 => drop(store.pin_item(PinKind::Task, task.id)),
                16 => drop(store.unpin_item(PinKind::Task, task.id)),
                17 => {
                    let wanted = labels.iter().filter(|_| dice.roll(2) == 0).map(|label| label.id.clone()).collect();
                    drop(store.set_task_labels(task.id, wanted));
                }
                18 => drop(store.archive_task(task.id)),
                _ => {
                    task.title = format!("Retitled {step}");
                    task.module_id = dice.pick(&modules).map(|module| module.id.clone());
                    drop(store.update_task(task));
                }
            }
        }
    }
}

#[test]
fn three_devices_doing_random_things_end_up_the_same() {
    // `SYNC_SEEDS=600 cargo test --release three_devices` for a longer run.
    let seeds = std::env::var("SYNC_SEEDS").ok().and_then(|value| value.parse().ok()).unwrap_or(40);
    for seed in 0..seeds {
        let cloud = FakeTurso::new();
        let devices = [device(&cloud), device(&cloud), device(&cloud)];
        let mut dice = Dice(seed);
        for step in 0..150 {
            let store = &devices[dice.roll(3)];
            act(store, &mut dice, step);
            if dice.roll(6) == 0 {
                sync(&devices[dice.roll(3)], &cloud);
            }
            if dice.roll(25) == 0 {
                tick();
            }
        }
        let mut settled = false;
        for _ in 0..12 {
            let moved: Vec<_> = devices.iter().map(|store| sync(store, &cloud)).collect();
            if moved.iter().all(|summary| *summary == super::SyncSummary::default()) {
                settled = true;
                break;
            }
        }
        assert!(settled, "seed {seed}: the devices never settled");
        assert_eq!(contents(&devices[0]), contents(&devices[1]), "seed {seed}");
        assert_eq!(contents(&devices[0]), contents(&devices[2]), "seed {seed}");
        for store in &devices {
            let conn = store.connection();
            let broken: i64 =
                conn.query_row("SELECT COUNT(*) FROM pragma_foreign_key_check", [], |row| row.get(0)).unwrap();
            assert_eq!(broken, 0, "seed {seed}");
            let clashes: i64 = conn
                .query_row(
                    "SELECT COUNT(*) FROM (SELECT 1 FROM task GROUP BY project_id, number HAVING COUNT(*) > 1)",
                    [],
                    |row| row.get(0),
                )
                .unwrap();
            assert_eq!(clashes, 0, "seed {seed}");
            let wrong_status: i64 = conn
                .query_row(
                    "SELECT COUNT(*) FROM task JOIN lane ON lane.id = task.lane_id WHERE lane.status != task.status",
                    [],
                    |row| row.get(0),
                )
                .unwrap();
            assert_eq!(wrong_status, 0, "seed {seed}");
        }
        // A device that joins now, from the cloud copy alone, matches too.
        let late = device(&cloud);
        sync(&late, &cloud);
        let moved = sync(&late, &cloud);
        assert_eq!(moved, super::SyncSummary::default(), "seed {seed}: a new device had repairs to make");
        assert_eq!(contents(&devices[0]), contents(&late), "seed {seed}");
    }
}

/// Sends requests with the `curl` command, for the test below.
struct Curl;

impl SyncTransport for Curl {
    fn post(&self, url: String, token: String, body: String) -> HttpReply {
        use std::io::Write;
        use std::process::{Command, Stdio};
        let failed = |error: String| HttpReply { status: 0, body: String::new(), error };
        let child = Command::new("curl")
            .args(["-sS", "-X", "POST", "--max-time", "30", "-H", "Content-Type: application/json"])
            .args([
                "-H",
                &format!("Authorization: Bearer {token}"),
                "--data-binary",
                "@-",
                "-w",
                "\n%{http_code}",
                &url,
            ])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn();
        let mut child = match child {
            Ok(child) => child,
            Err(error) => return failed(error.to_string()),
        };
        if let Some(mut stdin) = child.stdin.take() {
            let _ = stdin.write_all(body.as_bytes());
        }
        let output = match child.wait_with_output() {
            Ok(output) => output,
            Err(error) => return failed(error.to_string()),
        };
        if !output.status.success() {
            return failed(String::from_utf8_lossy(&output.stderr).trim().to_string());
        }
        let text = String::from_utf8_lossy(&output.stdout).into_owned();
        let (body, status) = text.rsplit_once('\n').unwrap_or((text.as_str(), "0"));
        HttpReply { status: status.trim().parse().unwrap_or(0), body: body.to_string(), error: String::new() }
    }
}

/// The same checks against a real Turso database, to prove the statements and the wire format on
/// Turso itself. It is skipped unless asked for:
///
/// ```text
/// OPENBOARD_TURSO_URL=libsql://name-org.turso.io OPENBOARD_TURSO_TOKEN=… \
///     cargo test real_turso_database -- --ignored --nocapture
/// ```
///
/// Use a database with nothing synced to it yet: the test refuses one that holds rows, and removes
/// its own rows when it is done.
#[test]
#[ignore = "needs OPENBOARD_TURSO_URL and OPENBOARD_TURSO_TOKEN"]
fn real_turso_database() {
    let url = std::env::var("OPENBOARD_TURSO_URL").expect("set OPENBOARD_TURSO_URL");
    let token = std::env::var("OPENBOARD_TURSO_TOKEN").expect("set OPENBOARD_TURSO_TOKEN");
    let curl: Arc<dyn SyncTransport> = Arc::new(Curl);
    let open = || {
        let store = ProjectStore::open(IN_MEMORY.into()).unwrap();
        store.set_sync_settings(url.clone(), token.clone()).unwrap();
        store
    };
    let remote = super::Remote {
        transport: &Curl,
        endpoint: format!("{}/v2/pipeline", super::normalized_url(&url).unwrap()),
        token: token.clone(),
    };

    let (mac, phone) = (open(), open());
    // An empty store has nothing to push, so this only makes the tables and reads what is there.
    mac.sync(curl.clone()).unwrap();
    let rows = remote.run(vec![("SELECT COUNT(*) FROM ob_row", vec![])]).unwrap();
    assert_eq!(rows[0].rows[0][0], json!(0), "this database already holds synced data; use an empty one");

    let project = mac.create_project("Sync check".into()).unwrap();
    let todo = first_lane(&mac, &project.id, TaskStatus::Todo);
    let task = mac.create_task(todo.clone(), "Écrire: “quotes”, emoji 🎉, and\nnew lines".into(), false).unwrap();
    for index in 0..(super::PUSH_ROWS + 20) {
        mac.create_task(todo.clone(), format!("Task {index}"), false).unwrap();
    }
    let pushed = mac.sync(curl.clone()).unwrap();
    println!("mac pushed {} rows", pushed.pushed);
    assert_eq!(mac.sync(curl.clone()).unwrap(), super::SyncSummary::default());

    let pulled = phone.sync(curl.clone()).unwrap();
    println!("phone pulled {} rows", pulled.pulled);
    assert_same(&mac, &phone);

    let mut edited = phone.tasks(project.id.clone()).unwrap().into_iter().find(|item| item.id == task.id).unwrap();
    edited.notes = "Edited on the phone".into();
    phone.update_task(edited).unwrap();
    phone.delete_task(phone.tasks(project.id.clone()).unwrap().last().unwrap().id.clone()).unwrap();
    phone.sync(curl.clone()).unwrap();
    mac.sync(curl.clone()).unwrap();
    assert_same(&mac, &phone);
    let views = remote.run(vec![("SELECT name FROM ob_project", vec![])]).unwrap();
    assert_eq!(views[0].rows[0][0], json!("Sync check"));

    remote.run(vec![("DELETE FROM ob_row", vec![]), ("DELETE FROM ob_meta", vec![])]).unwrap();
    println!("real Turso database: all checks passed, test rows removed");
}
