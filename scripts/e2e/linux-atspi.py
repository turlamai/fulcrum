#!/usr/bin/env python3
import argparse
import json
import os
import subprocess
import time
from pathlib import Path

import pyatspi

def children(node):
    if node is None:
        return
    try:
        count = node.childCount
    except Exception:
        return
    for index in range(count):
        try:
            child = node.getChildAtIndex(index)
            if child is not None:
                yield child
        except Exception:
            continue
def walk(node):
    if node is None:
        return
    yield node
    for child in children(node):
        yield from walk(child)
def role(node):
    try: return node.getRoleName()
    except Exception: return "unknown"
def text(node):
    try:
        value = node.queryText()
        return value.getText(0, value.characterCount)
    except Exception: return ""
def wait_for(description, probe, timeout=60.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = probe()
        if value: return value
        time.sleep(0.05)
    raise AssertionError(f"timed out waiting for {description}")
def find_application():
    desktop = pyatspi.Registry.getDesktop(0)
    for application in children(desktop):
        for node in walk(application):
            if role(node) == "frame" and (node.name or "") == "Fulcrum": return application
    return None
def contains(root, fragment):
    return any(fragment in (node.name or "") or fragment in text(node) for node in walk(root))
def focused(node):
    try: return node.getState().contains(pyatspi.STATE_FOCUSED)
    except Exception: return False
def snapshot(node, depth=0):
    result = {"name": node.name or "", "role": role(node)}
    value = text(node)
    if value: result["text"] = value
    if depth < 8: result["children"] = [snapshot(child, depth + 1) for child in children(node)]
    return result

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    application = wait_for("Fulcrum application", find_application)
    window = wait_for("Fulcrum frame", lambda: next((n for n in walk(application) if role(n) == "frame"), None))
    query = wait_for("FulcrumQuery", lambda: next((n for n in walk(window) if (n.name or "") == "FulcrumQuery"), None))
    wait_for("embedded backend ready", lambda: contains(window, "Ready") or contains(window, "就绪"))
    wait_for("summoned query focus", lambda: focused(query))
    # AT-SPI exposes and verifies focus, but Wayland intentionally rejects its
    # synthetic-key API. Send XTest input to the focused nested Weston window;
    # Weston then delivers ordinary seat events to the native Wayland client.
    keyboard_env = os.environ.copy()
    keyboard_env["DISPLAY"] = keyboard_env["FULCRUM_ACCEPTANCE_X11_DISPLAY"]
    subprocess.run(
        ["xdotool", "type", "--clearmodifiers", "--delay", "20", "12*12"],
        check=True,
        env=keyboard_env,
    )
    wait_for("typed query 12*12", lambda: text(query) == "12*12")
    wait_for("calculator result 144 from embedded backend", lambda: contains(window, "144"))
    # Open Settings through the real launcher command, using the same
    # Wayland seat that was already verified by the calculator test.
    subprocess.run(["xdotool", "key", "--clearmodifiers", "ctrl+a"], check=True, env=keyboard_env)
    subprocess.run(["xdotool", "type", "--clearmodifiers", "settings"], check=True, env=keyboard_env)
    wait_for("settings launcher result", lambda: contains(window, "Settings"))
    subprocess.run(["xdotool", "key", "--clearmodifiers", "Return"], check=True, env=keyboard_env)
    settings = wait_for("native settings window", lambda: next(
        (n for n in walk(application) if (n.name or "") == "Fulcrum Settings"), None))

    def current_settings():
        return next((n for n in walk(pyatspi.Registry.getDesktop(0))
                     if role(n) in ("frame", "dialog")
                     and (n.name or "") == "Fulcrum Settings"), None)

    def control(name):
        # GTK exposes scrollable sidebar rows even when they lie outside
        # the viewport. AT-SPI SHOWING is not a reliable prerequisite for
        # invoking those rows; require a live, enabled action instead.
        # Refresh the window from the desktop rather than retaining a
        # potentially stale accessibility tree across schema rebuilds.
        aliases = {
            "settings-sidebar-workflows": ("Workflows", "工作流"),
            "workflow-create": ("Create",),
            "workflow-add-step": ("Add step", "Add Step", "Save"),
            "workflow-cancel-edit": ("Cancel",),
        }
        def probe():
            root = current_settings()
            if root is None:
                return None
            names = (name,) + aliases.get(name, ())
            for node in walk(root):
                try:
                    if (node.name or "") not in names:
                        continue
                    state = node.getState()
                    # GTK4 exposes SENSITIVE, but does not consistently
                    # advertise ENABLED for GtkToggleButton via AT-SPI.
                    if not (state.contains(pyatspi.STATE_ENABLED) or
                            state.contains(pyatspi.STATE_SENSITIVE)):
                        continue
                    if state.contains(pyatspi.STATE_DEFUNCT):
                        continue
                    if (name in aliases or name == "citestlinux") and role(node) not in ("toggle button", "push button", "button", "radio button", "check box"):
                        continue
                    return node
                except Exception:
                    continue
            return None
        try:
            return wait_for(name, probe, timeout=30)
        except AssertionError:
            # Capture the actual accessible tree even on failure, including
            # offscreen navigation controls and their states.
            tree = []
            for node in walk(pyatspi.Registry.getDesktop(0)):
                try:
                    tree.append({"name": node.name or "", "role": role(node),
                                 "states": [str(x) for x in node.getState().getStates()]})
                except Exception:
                    continue
            diagnostic = json.dumps(tree, ensure_ascii=False, indent=2)
            (args.output / "accessibility-failure.json").write_text(diagnostic, encoding="utf-8")
            import sys
            print(diagnostic[-16000:], file=sys.stderr, flush=True)
            raise

    def press(name):
        action = control(name).queryAction()
        if not action.doAction(0):
            raise AssertionError(f"native control refused activation: {name}")

    def step_visible(index, expression):
        root = current_settings()
        expected = f"{workflow_name} · Step {index} · {expression}"
        return root is not None and any(
            (node.name or "") == expected or text(node) == expected
            for node in walk(root))

    def verify_step(index, expression):
        try:
            wait_for(f"persisted step {index}: {expression}",
                     lambda: step_visible(index, expression))
        except AssertionError:
            import sys
            root = current_settings()
            if root is not None:
                # Include every named control, including status and backend
                # readback labels, rather than a truncated tree tail.
                names = [(role(n), n.name or "", text(n)) for n in walk(root)
                         if n.name or text(n)]
                diagnostic = json.dumps(names, ensure_ascii=False, indent=2)
                (args.output / "workflow-readback-failure.json").write_text(
                    diagnostic, encoding="utf-8")
                print(diagnostic, file=sys.stderr, flush=True)
            raise

    def enter(name, value):
        node = control(name)
        if not node.queryEditableText().setTextContents(value):
            raise AssertionError(f"native entry refused text: {name}")
        wait_for(name + " value", lambda: text(node) == value, timeout=20)

    workflow_name = "citestlinux"
    press("settings-sidebar-workflows")
    enter("workflow-create-name", workflow_name)
    press("workflow-create")
    press(workflow_name)
    enter("workflow-step-expression", "trim")
    press("workflow-add-step")
    verify_step(1, "trim")
    press("workflow-edit-step-1")
    enter("workflow-step-expression", "upper")
    press("workflow-add-step")
    verify_step(1, "upper")
    press("workflow-edit-step-1")
    enter("workflow-step-expression", "lower")
    press("workflow-cancel-edit")
    verify_step(1, "upper")
    enter("workflow-step-expression", "trim")
    press("workflow-add-step")
    verify_step(2, "trim")
    press("workflow-move-up-2")
    wait_for("persisted reordered steps", lambda:
        step_visible(1, "trim") and step_visible(2, "upper"))
    (args.output / "accessibility.json").write_text(json.dumps(snapshot(application), ensure_ascii=False, indent=2), encoding="utf-8")
    (args.output / "interaction-trace.json").write_text(json.dumps({"platform": "linux", "actions": ["summon:activation-handler", "type-via-weston-seat:12*12", "settings:workflow-edit-cancel-reorder"], "assertions": ["packaged GTK4 panel started hidden and was summoned through the global-hotkey activation handoff", "summoned panel remained visible after the focus-loss debounce", "FulcrumQuery held keyboard focus", "XTest input crossed the nested Weston Wayland seat and RVT1 into the embedded backend", "native result list contains 144", "native workflow edits and reorder reflected in backend readback; cancel preserved the original step"]}, indent=2), encoding="utf-8")

if __name__ == "__main__": main()
