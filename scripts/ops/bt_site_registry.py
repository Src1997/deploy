#!/usr/bin/env python3
"""受控维护宝塔 Windows site.db 的站点分类、备注与域名登记。

仅用于 modern-go 面板没有可用域名管理 API 的场景。Nginx vhost 仍需由
bootstrap-winvm.ps1 同步；本脚本不管理 Python project_config，也不删除站点。

用法（在宝塔服务器上）：
    python bt_site_registry.py --db D:/BtSoft/panel/data/db/site.db \
        --site fin.local --domain AI.feiyanea.com --ps financial-web --backup

退出码：0 成功/幂等；2 参数或数据冲突；3 数据库错误。
"""

from __future__ import annotations

import argparse
from datetime import datetime
import json
import shutil
import sqlite3
import sys
from pathlib import Path
from typing import Any


def _site(conn: sqlite3.Connection, site_name: str) -> sqlite3.Row:
    row = conn.execute("SELECT id,name,ps,project_type FROM sites WHERE name=?", (site_name,)).fetchone()
    if row is None:
        raise ValueError(f"站点不存在：{site_name}")
    return row


def ensure_site(
    db_path: str | Path,
    *,
    site_name: str,
    domain: str = "",
    ps: str = "",
    migrate_from_site: str = "",
) -> dict[str, Any]:
    """确保站点备注和域名归属正确；重复执行不产生重复域名。"""
    path = Path(db_path)
    if not path.is_file():
        raise ValueError(f"site.db 不存在：{path}")
    domain = domain.strip()
    conn = sqlite3.connect(str(path), timeout=10)
    conn.row_factory = sqlite3.Row
    try:
        conn.execute("BEGIN IMMEDIATE")
        site = _site(conn, site_name)
        site_id = int(site["id"])
        changed_ps = False
        if ps and site["ps"] != ps:
            conn.execute("UPDATE sites SET ps=? WHERE id=?", (ps, site_id))
            changed_ps = True

        domain_added = False
        if domain:
            owned = conn.execute(
                "SELECT pid,name FROM domain WHERE lower(name)=lower(?)", (domain,)
            ).fetchall()
            for row in owned:
                owner_id = int(row["pid"])
                if owner_id == site_id:
                    continue
                if migrate_from_site:
                    source = conn.execute(
                        "SELECT id FROM sites WHERE id=? AND name=?",
                        (owner_id, migrate_from_site),
                    ).fetchone()
                    if source is None:
                        raise ValueError(
                            f"域名 {domain} 属于 pid={owner_id}，不是允许迁移的站点 {migrate_from_site}"
                        )
                    conn.execute("DELETE FROM domain WHERE pid=? AND lower(name)=lower(?)", (owner_id, domain))
                    print(f"domain_migrated={domain} from_pid={owner_id} to_pid={site_id}")
                else:
                    raise ValueError(f"域名 {domain} 已登记在其他站点 pid={owner_id}")
            current_owned = conn.execute(
                "SELECT 1 FROM domain WHERE pid=? AND lower(name)=lower(?)",
                (site_id, domain),
            ).fetchone()
            if current_owned is None:
                conn.execute(
                    "INSERT INTO domain (pid,name,port,addtime) VALUES (?, ?, 80, ?)",
                    (site_id, domain, datetime.now().strftime("%Y-%m-%d %H:%M:%S")),
                )
                domain_added = True
        conn.commit()
        return {
            "site_id": site_id,
            "ps_changed": changed_ps,
            "domain_added": domain_added,
            "domain": domain,
        }
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()


def ensure_project_type(
    db_path: str | Path,
    *,
    site_name: str,
    project_type: str,
    allowed_current: tuple[str, ...] = ("html", "php"),
) -> bool:
    """在普通前端站点的 PHP/html 分类间受控转换，禁止触碰 Python 等项目。

    Windows modern-go 实测：project_type=html 后面板 datalist 的
    search_type=html 查询会返回该站，search_type=PHP 不再返回；
    因此可用于把 Vue 纯静态前端归入 HTML 项目。显式 --project-type php
    仍可用于恢复旧分组（写回面板历史使用的大写 PHP）。
    """
    target = project_type.strip().lower()
    if target not in ("html", "php"):
        raise ValueError("普通站点分类仅支持 html/php，禁止修改 Python 等项目")
    path = Path(db_path)
    if not path.is_file():
        raise ValueError(f"site.db 不存在：{path}")
    conn = sqlite3.connect(str(path), timeout=10)
    conn.row_factory = sqlite3.Row
    try:
        conn.execute("BEGIN IMMEDIATE")
        site = _site(conn, site_name)
        actual = str(site["project_type"] or "")
        # 旧 PHP 列表存在精确 project_type='PHP' 查询，恢复时保留历史大写规范；
        # HTML 按 Linux/现代面板约定使用小写 html。
        stored_type = "PHP" if target == "php" else "html"
        if actual == stored_type:
            conn.rollback()
            return False
        if actual.lower() not in {value.lower() for value in allowed_current}:
            raise ValueError(
                f"站点 {site_name} 当前 project_type={actual!r}，"
                f"不在允许校正范围 {allowed_current}；拒绝修改"
            )
        conn.execute("UPDATE sites SET project_type=? WHERE id=?", (stored_type, site["id"]))
        conn.commit()
        return True
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()


def project_type_of(db_path: str | Path, *, site_name: str) -> str:
    """只读获取站点分类，保留数据库中的原始大小写用于诊断。"""
    path = Path(db_path)
    conn = sqlite3.connect(f"file:{path.as_posix()}?mode=ro", uri=True, timeout=10)
    conn.row_factory = sqlite3.Row
    try:
        return str(_site(conn, site_name)["project_type"] or "")
    finally:
        conn.close()


def ensure_python_name(db_path: str | Path, *, site_name: str, python_name: str) -> bool:
    """对齐 Python 项目的展示元数据，不改变 command/service_name/端口等配置。"""
    path = Path(db_path)
    if not path.is_file():
        raise ValueError(f"site.db 不存在：{path}")
    if not python_name.startswith("python_"):
        raise ValueError("python_name 必须是面板 python_* 环境标识")
    conn = sqlite3.connect(str(path), timeout=10)
    conn.row_factory = sqlite3.Row
    try:
        conn.execute("BEGIN IMMEDIATE")
        site = _site(conn, site_name)
        if str(site["project_type"]).lower() != "python":
            raise ValueError(f"站点 {site_name} 不是 Python 项目，拒绝更新 Python 元数据")
        row = conn.execute("SELECT project_config FROM sites WHERE id=?", (site["id"],)).fetchone()
        try:
            config = json.loads(row["project_config"] or "{}")
        except (TypeError, json.JSONDecodeError) as exc:
            raise ValueError(f"站点 {site_name} 的 project_config 不是有效 JSON") from exc
        if not isinstance(config, dict):
            raise ValueError(f"站点 {site_name} 的 project_config 不是对象")
        if config.get("python_name") == python_name:
            conn.rollback()
            return False
        config["python_name"] = python_name
        conn.execute(
            "UPDATE sites SET project_config=? WHERE id=?",
            (json.dumps(config, ensure_ascii=False, separators=(",", ":")), site["id"]),
        )
        conn.commit()
        return True
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()


def python_name_of(db_path: str | Path, *, site_name: str) -> str:
    """只读获取 Python 项目当前登记的环境标识。"""
    path = Path(db_path)
    if not path.is_file():
        raise ValueError(f"site.db 不存在：{path}")
    conn = sqlite3.connect(f"file:{path.as_posix()}?mode=ro", uri=True, timeout=10)
    conn.row_factory = sqlite3.Row
    try:
        site = _site(conn, site_name)
        row = conn.execute("SELECT project_config FROM sites WHERE id=?", (site["id"],)).fetchone()
        try:
            config = json.loads(row["project_config"] or "{}")
        except (TypeError, json.JSONDecodeError):
            return ""
        return str(config.get("python_name") or "") if isinstance(config, dict) else ""
    finally:
        conn.close()


def domain_exists(db_path: str | Path, *, site_name: str, domain: str) -> bool:
    """只读检查域名是否已登记到指定站点。"""
    path = Path(db_path)
    if not path.is_file():
        raise ValueError(f"site.db 不存在：{path}")
    conn = sqlite3.connect(f"file:{path.as_posix()}?mode=ro", uri=True, timeout=10)
    conn.row_factory = sqlite3.Row
    try:
        site = _site(conn, site_name)
        row = conn.execute(
            "SELECT 1 FROM domain WHERE pid=? AND lower(name)=lower(?)",
            (site["id"], domain.strip()),
        ).fetchone()
        return row is not None
    finally:
        conn.close()


def main() -> int:
    parser = argparse.ArgumentParser(description="宝塔 site.db 域名/备注幂等登记")
    parser.add_argument("--db", required=True)
    parser.add_argument("--site", required=True)
    parser.add_argument("--domain", action="append", default=[], help="可重复传入多个登记域名")
    parser.add_argument("--ps", default="")
    parser.add_argument("--python-name", default="", help="仅用于 Python 项目：对齐面板展示的 python_* 标识")
    parser.add_argument("--project-type", default="", help="前端普通站点分类：html（归入 HTML 项目）或 php（恢复旧分组）")
    parser.add_argument("--backup", action="store_true", help="写入前复制一份带时间戳的数据库")
    parser.add_argument(
        "--migrate-from-site",
        default="",
        help="仅允许从指定名称的旧站点移走冲突域名（如 default.com）；默认禁止跨站迁移",
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="只读检查：域名、--python-name 或 --project-type；三者按上述顺序优先判断",
    )
    args = parser.parse_args()

    try:
        if args.check:
            if args.python_name:
                actual = python_name_of(args.db, site_name=args.site)
                print(f"python_name={actual}")
                return 0 if actual == args.python_name else 1
            if args.project_type:
                actual = project_type_of(args.db, site_name=args.site)
                print(f"project_type={actual}")
                return 0 if actual.lower() == args.project_type.lower() else 1
            if len(args.domain) != 1:
                raise ValueError("--check 需要且只能提供一个 --domain")
            exists = domain_exists(args.db, site_name=args.site, domain=args.domain[0])
            print(f"domain_exists={str(exists).lower()}")
            return 0 if exists else 1
        if args.backup:
            source = Path(args.db)
            backup = source.with_name(source.name + ".bak-" + datetime.now().strftime("%Y%m%d-%H%M%S"))
            shutil.copy2(source, backup)
            print(f"backup={backup}")
        if args.python_name:
            changed = ensure_python_name(args.db, site_name=args.site, python_name=args.python_name)
            print(f"python_name_changed={str(changed).lower()}")
        if args.project_type:
            changed = ensure_project_type(args.db, site_name=args.site, project_type=args.project_type)
            print(f"project_type_changed={str(changed).lower()}")
        result: dict[str, Any] = {"site_id": "", "ps_changed": False, "domain_added": 0}
        for domain in args.domain or [""]:
            current = ensure_site(
                args.db,
                site_name=args.site,
                domain=domain,
                ps=args.ps,
                migrate_from_site=args.migrate_from_site,
            )
            result["site_id"] = current["site_id"]
            result["ps_changed"] = result["ps_changed"] or current["ps_changed"]
            result["domain_added"] += int(current["domain_added"])
    except (ValueError, sqlite3.Error) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2 if isinstance(exc, ValueError) else 3
    print(
        "site_id={site_id} ps_changed={ps_changed} domain_added={domain_added}".format(**result)
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
