"""宝塔 Windows site.db 受控登记工具测试（不依赖真实面板）。"""

from __future__ import annotations

import importlib.util
import json
import sqlite3
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "ops" / "bt_site_registry.py"
SPEC = importlib.util.spec_from_file_location("bt_site_registry", SCRIPT)
assert SPEC and SPEC.loader
registry = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(registry)


@pytest.fixture()
def db(tmp_path: Path) -> Path:
    path = tmp_path / "site.db"
    conn = sqlite3.connect(path)
    conn.executescript(
        """
        CREATE TABLE sites (
            id INTEGER PRIMARY KEY, name TEXT, path TEXT, ps TEXT,
            project_type TEXT, project_config TEXT
        );
        CREATE TABLE domain (
            id INTEGER PRIMARY KEY AUTOINCREMENT, pid INTEGER, name TEXT,
            port INTEGER, addtime TEXT
        );
        INSERT INTO sites (id,name,path,ps,project_type,project_config)
        VALUES (2,'fin.local','C:/web','old','PHP','{}'),
               (3,'financial-api','C:/api','api','Python','{"command":"uvicorn","python_name":"old"}');
        INSERT INTO domain (id,pid,name,port,addtime)
        VALUES (3,2,'fin.local',80,'2026-01-01');
        """
    )
    conn.commit()
    conn.close()
    return path


def test_ensure_domain_and_ps_are_idempotent_and_site_scoped(db: Path) -> None:
    result = registry.ensure_site(
        db,
        site_name="fin.local",
        domain="AI.feiyanea.com",
        ps="financial-web",
    )
    assert result["site_id"] == 2
    assert result["domain_added"] is True

    again = registry.ensure_site(
        db,
        site_name="fin.local",
        domain="AI.feiyanea.com",
        ps="financial-web",
    )
    assert again["domain_added"] is False

    conn = sqlite3.connect(db)
    domains = [row[0] for row in conn.execute("SELECT name FROM domain WHERE pid=2 ORDER BY id")]
    ps = conn.execute("SELECT ps FROM sites WHERE id=2").fetchone()[0]
    api_ps = conn.execute("SELECT ps FROM sites WHERE id=3").fetchone()[0]
    conn.close()
    assert domains == ["fin.local", "AI.feiyanea.com"]
    assert ps == "financial-web"
    assert api_ps == "api"


def test_ip_can_move_only_from_default_site_and_then_is_idempotent(db: Path) -> None:
    conn = sqlite3.connect(db)
    conn.execute("INSERT INTO sites (id,name,path,ps,project_type,project_config) VALUES (1,'default.com','D:/www','default','PHP','{}')")
    conn.execute("INSERT INTO domain (pid,name,port,addtime) VALUES (1,'204.12.234.50',80,'now')")
    conn.commit()
    conn.close()

    with pytest.raises(ValueError, match="不是允许迁移"):
        registry.ensure_site(db, site_name="fin.local", domain="204.12.234.50", migrate_from_site="other.com")

    result = registry.ensure_site(
        db,
        site_name="fin.local",
        domain="204.12.234.50",
        migrate_from_site="default.com",
    )
    assert result["domain_added"] is True
    again = registry.ensure_site(
        db,
        site_name="fin.local",
        domain="204.12.234.50",
        migrate_from_site="default.com",
    )
    assert again["domain_added"] is False
    conn = sqlite3.connect(db)
    owners = [row[0] for row in conn.execute("SELECT pid FROM domain WHERE name='204.12.234.50'")]
    conn.close()
    assert owners == [2]


def test_python_name_update_preserves_command_and_rejects_static_site(db: Path) -> None:
    changed = registry.ensure_python_name(
        db, site_name="financial-api", python_name="python_python3.13.11"
    )
    assert changed is True
    assert registry.ensure_python_name(
        db, site_name="financial-api", python_name="python_python3.13.11"
    ) is False
    conn = sqlite3.connect(db)
    config = json.loads(conn.execute("SELECT project_config FROM sites WHERE id=3").fetchone()[0])
    conn.close()
    assert config["python_name"] == "python_python3.13.11"
    assert config["command"] == "uvicorn"
    with pytest.raises(ValueError, match="不是 Python 项目"):
        registry.ensure_python_name(db, site_name="fin.local", python_name="python_python3.13.11")


def test_frontend_type_moves_php_html_and_back_but_never_touches_api(db: Path) -> None:
    changed = registry.ensure_project_type(db, site_name="fin.local", project_type="html")
    assert changed is True
    assert registry.project_type_of(db, site_name="fin.local") == "html"
    assert registry.ensure_project_type(db, site_name="fin.local", project_type="html") is False

    changed = registry.ensure_project_type(db, site_name="fin.local", project_type="php")
    assert changed is True
    assert registry.project_type_of(db, site_name="fin.local") == "PHP"
    assert registry.ensure_project_type(db, site_name="fin.local", project_type="php") is False

    conn = sqlite3.connect(db)
    api_type = conn.execute("SELECT project_type FROM sites WHERE id=3").fetchone()[0]
    conn.close()
    assert api_type == "Python"
    with pytest.raises(ValueError, match="拒绝修改"):
        registry.ensure_project_type(db, site_name="financial-api", project_type="html")


def test_ensure_site_rejects_unknown_site_and_domain_owned_elsewhere(db: Path) -> None:
    with pytest.raises(ValueError, match="站点不存在"):
        registry.ensure_site(db, site_name="missing", domain="AI.example.com")

    conn = sqlite3.connect(db)
    conn.execute("INSERT INTO domain (pid,name,port,addtime) VALUES (3,'AI.example.com',80,'now')")
    conn.commit()
    conn.close()
    with pytest.raises(ValueError, match="其他站点"):
        registry.ensure_site(db, site_name="fin.local", domain="AI.example.com")
