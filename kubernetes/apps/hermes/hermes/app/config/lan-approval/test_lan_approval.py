"""Tests for the lan-approval Hermes plugin. Not shipped (not in the ConfigMap).

Run: python -m pytest kubernetes/apps/hermes/hermes/app/config/lan-approval/ -q
"""
import importlib.util
import pathlib

import pytest

_SPEC = importlib.util.spec_from_file_location(
    "lan_approval", pathlib.Path(__file__).with_name("__init__.py"))
lan = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(lan)


@pytest.fixture
def interactive(monkeypatch):
    monkeypatch.setattr(lan, "_in_cron", lambda: False)


@pytest.fixture
def cron(monkeypatch):
    monkeypatch.setattr(lan, "_in_cron", lambda: True)


def test_terminal_lan_ip_asks(interactive):
    r = lan.on_pre_tool_call(tool_name="terminal", args={"command": "curl http://172.16.20.2"})
    assert r["action"] == "approve"
    assert "172.16.20." in r["message"]
    assert r["rule_key"] == "lan-approval:172.16.20.2"


def test_cron_lan_ip_blocks(cron):
    r = lan.on_pre_tool_call(tool_name="terminal", args={"command": "curl http://172.16.20.2"})
    assert r["action"] == "block"


def test_execute_code_lan_ip_asks(interactive):
    r = lan.on_pre_tool_call(tool_name="execute_code",
                             args={"code": "requests.get('http://172.16.20.11:8006')"})
    assert r["action"] == "approve"


def test_write_file_content_lan_ip_asks(interactive):
    r = lan.on_pre_tool_call(tool_name="write_file", args={"path": "x.yml", "content": "host: 172.16.20.50"})
    assert r["action"] == "approve"


def test_nested_args_are_scanned(interactive):
    r = lan.on_pre_tool_call(tool_name="mcp_thing", args={"opts": {"targets": ["a", "172.16.20.14"]}})
    assert r["action"] == "approve"


def test_chained_command_without_lan_passes(interactive):
    assert lan.on_pre_tool_call(tool_name="terminal",
                                args={"command": "kubectl get pods | grep x && echo ok"}) is None


def test_other_ranges_pass(interactive):
    for text in ("10.96.0.1", "172.16.2.1", "172.16.200.5", "192.168.1.1"):
        assert lan.on_pre_tool_call(tool_name="terminal", args={"command": f"ping {text}"}) is None


def test_missing_args_pass(interactive):
    assert lan.on_pre_tool_call(tool_name="terminal", args=None) is None
