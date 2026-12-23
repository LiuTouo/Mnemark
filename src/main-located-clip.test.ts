// @vitest-environment jsdom

import { beforeEach, describe, expect, it, vi } from "vitest";
import panelHtml from "../index.html?raw";
import type { Clip } from "./types";

const tauri = vi.hoisted(() => ({
  invoke: vi.fn(),
  listen: vi.fn(async () => () => {}),
  onFocusChanged: vi.fn(async () => () => {}),
  currentMonitor: vi.fn(async () => null),
  drawerOverlay: {
    open: false,
    close: vi.fn(() => {
      if (!tauri.drawerOverlay.open) return false;
      tauri.drawerOverlay.open = false;
      return true;
    }),
  },
}));

vi.mock("@tauri-apps/api/core", () => ({ invoke: tauri.invoke }));
vi.mock("@tauri-apps/api/event", () => ({ listen: tauri.listen }));
vi.mock("@tauri-apps/api/window", () => ({
  currentMonitor: tauri.currentMonitor,
  getCurrentWindow: () => ({
    onFocusChanged: tauri.onFocusChanged,
    onScaleChanged: async () => () => {},
  }),
}));
vi.mock("./preview", () => ({ mountPreview: vi.fn(async () => {}) }));
vi.mock("./favorites", () => ({
  mountDrawerRenderer: () => ({
    isAnyOverlayOpen: () => tauri.drawerOverlay.open,
    closeOverlays: tauri.drawerOverlay.close,
    cancel: () => null,
    render: vi.fn(),
    requestCreate: vi.fn(),
  }),
}));
vi.mock("./drawer-view-tauri", () => {
  const view = {
    generation: 1,
    open: false,
    selectedCollection: null,
    collections: [],
    activeSnapshots: [],
  };
  let subscriber: ((next: typeof view, previous: typeof view | null) => void) | null = null;
  const projection = {
    currentView: null as typeof view | null,
    subscribe(listener: typeof subscriber) {
      subscriber = listener;
      return () => {};
    },
    async startup() {
      projection.currentView = view;
      subscriber?.(view, null);
      return view;
    },
    async retryIfStale() {
      return view;
    },
    async refresh() {
      return view;
    },
    async toggle() {
      return { status: "published", view };
    },
    async setOpen() {
      return { status: "published", view };
    },
    async select() {
      return { status: "published", view };
    },
  };
  return { drawerViewProjection: projection };
});

function clip(id: string, preview: string): Clip {
  return {
    id,
    kind: "Text",
    text_content: preview,
    file_paths: null,
    thumbnail_base64: null,
    content_hash: `hash-${id}`,
    preview,
    note: null,
    truncated: false,
    source_exe: "test.exe",
    source_title: "Test",
    source_icon: null,
    captured_at: 1,
    pinned: false,
    byte_size: preview.length,
  };
}

function commandCalls(command: string) {
  return tauri.invoke.mock.calls.filter(([called]) => called === command);
}

describe("Panel located Clip callers", () => {
  beforeEach(() => {
    vi.resetModules();
    tauri.invoke.mockReset();
    tauri.listen.mockClear();
    tauri.onFocusChanged.mockClear();
    tauri.currentMonitor.mockClear();
    tauri.drawerOverlay.open = false;
    tauri.drawerOverlay.close.mockClear();
    document.documentElement.innerHTML = panelHtml;
    Object.defineProperty(document, "hasFocus", { configurable: true, value: () => true });
    HTMLElement.prototype.scrollIntoView = vi.fn();
    HTMLElement.prototype.setPointerCapture = vi.fn();
    HTMLElement.prototype.releasePointerCapture = vi.fn();

    const clips = [clip("clip-a", "First"), clip("clip-b", "Second")];
    tauri.invoke.mockImplementation(async (command: string, args?: Record<string, unknown>) => {
      switch (command) {
        case "get_config":
          return { language: "zh-TW", preview_enabled: true };
        case "get_clips":
          return clips;
        case "get_current_clip_hash":
          return clips[0].content_hash;
        case "copy_located_clip":
          return "copied";
        case "set_located_clip_note":
          return String(args?.note ?? "") || null;
        case "get_active_clip_preview":
          return null;
        case "set_main_workspace_layout":
          return { cssWidth: window.innerWidth, cssHeight: window.innerHeight };
        default:
          return undefined;
      }
    });
  });

  it("keeps row, keyboard, menu, preview, note, resync, and render wired to locators", async () => {
    await import("./main");
    window.dispatchEvent(new Event("DOMContentLoaded"));

    await vi.waitFor(() => {
      expect(document.querySelectorAll("#clip-list .clip-item")).toHaveLength(2);
      expect(commandCalls("show_located_clip_preview").length).toBeGreaterThan(0);
    });

    const firstRow = document.querySelector<HTMLElement>("#clip-list .clip-item")!;
    expect(firstRow.classList.contains("is-current")).toBe(true);
    expect(document.querySelectorAll("#clip-list .clip-item.is-current")).toHaveLength(1);
    firstRow.click();
    await vi.waitFor(() => {
      expect(commandCalls("paste_located_clip")).toContainEqual([
        "paste_located_clip",
        { locator: { scope: "history", id: "clip-a" } },
      ]);
    });

    document.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
    await vi.waitFor(() => expect(commandCalls("paste_located_clip")).toHaveLength(2));

    const copyButton = document.querySelector<HTMLButtonElement>(
      "#clip-list .clip-item .clip-action-btn:not(.pin-btn):not(.more-btn)",
    )!;
    copyButton.click();
    await vi.waitFor(() => {
      expect(commandCalls("copy_located_clip")).toContainEqual([
        "copy_located_clip",
        { locator: { scope: "history", id: "clip-a" } },
      ]);
    });

    document.dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true }));
    await vi.waitFor(() => {
      expect(document.querySelector<HTMLElement>("#clip-list .clip-item.selected")?.dataset.clipId)
        .toBe("clip-b");
      expect(commandCalls("show_located_clip_preview")).toContainEqual([
        "show_located_clip_preview",
        { locator: { scope: "history", id: "clip-b" } },
      ]);
    });
    document.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
    await vi.waitFor(() => {
      expect(commandCalls("paste_located_clip")).toContainEqual([
        "paste_located_clip",
        { locator: { scope: "history", id: "clip-b" } },
      ]);
    });

    document.querySelector<HTMLButtonElement>("#clip-list .clip-item.selected .more-btn")!.click();
    document.querySelector<HTMLButtonElement>("#clip-action-menu button")!.click();
    const noteInput = document.getElementById("note-input") as HTMLTextAreaElement;
    noteInput.value = "memo";
    noteInput.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
    await vi.waitFor(() => {
      expect(commandCalls("set_located_clip_note")).toContainEqual([
        "set_located_clip_note",
        { locator: { scope: "history", id: "clip-b" }, note: "memo" },
      ]);
    });

    await vi.waitFor(() => expect(tauri.onFocusChanged).toHaveBeenCalledOnce());
    const focusCalls = tauri.onFocusChanged.mock.calls as unknown as Array<[
      (event: { payload: boolean }) => void,
    ]>;
    const focusListener = focusCalls[0][0];
    focusListener({ payload: true });
    await vi.waitFor(() => expect(commandCalls("get_active_clip_preview").length).toBeGreaterThan(0));
  });

  it("does not save the note when Enter is pressed on a dialog button", async () => {
    await import("./main");
    window.dispatchEvent(new Event("DOMContentLoaded"));
    await vi.waitFor(() => expect(document.querySelectorAll("#clip-list .clip-item")).toHaveLength(2));

    document.querySelector<HTMLButtonElement>("#clip-list .clip-item .more-btn")!.click();
    document.querySelector<HTMLButtonElement>("#clip-action-menu button")!.click();
    const noteCancel = document.getElementById("note-cancel") as HTMLButtonElement;
    noteCancel.focus();
    const enter = new KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true });
    noteCancel.dispatchEvent(enter);

    expect(enter.defaultPrevented).toBe(false);
    expect(commandCalls("set_located_clip_note")).toHaveLength(0);
  });

  it("preserves scroll when toggling older rows and still scrolls for keyboard navigation", async () => {
    await import("./main");
    window.dispatchEvent(new Event("DOMContentLoaded"));
    await vi.waitFor(() => expect(document.querySelectorAll("#clip-list .clip-item")).toHaveLength(2));

    const list = document.getElementById("clip-list")!;
    const scrollIntoView = vi.fn(function (this: HTMLElement) {
      list.scrollTop = Number(this.dataset.index) * 100;
    });
    HTMLElement.prototype.scrollIntoView = scrollIntoView;
    list.scrollTop = 100;
    document.getElementById("selection-toggle")!.click();
    expect(list.scrollTop).toBe(100);

    for (const selector of [".selection-checkbox", ""]) {
      for (const checked of [true, false]) {
        scrollIntoView.mockClear();
        document.querySelector<HTMLElement>(`[data-clip-id="clip-b"] ${selector}`.trim())!.click();
        expect(document.querySelector('[data-clip-id="clip-b"] .selection-checkbox')?.getAttribute("aria-checked"))
          .toBe(String(checked));
        expect(list.scrollTop).toBe(100);
        expect(scrollIntoView).not.toHaveBeenCalled();
      }
    }

    document.getElementById("selection-all")!.click();
    expect(list.scrollTop).toBe(100);
    document.getElementById("selection-all")!.click();
    expect(list.scrollTop).toBe(100);
    expect(commandCalls("paste_located_clip")).toHaveLength(0);

    document.dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true }));
    expect(scrollIntoView).toHaveBeenCalledWith({ block: "nearest" });
    expect(document.querySelector(".clip-item.selected")?.getAttribute("data-clip-id")).toBe("clip-b");
  });

  it("marquee-drags a selection rectangle over the list", async () => {
    const clips = ["a", "b", "c", "d", "e"].map((id) => clip(id, id));
    tauri.invoke.mockImplementation(async (command: string) => {
      switch (command) {
        case "get_config":
          return { language: "zh-TW", preview_enabled: false };
        case "get_clips":
          return clips;
        case "get_active_clip_preview":
          return null;
        case "set_main_workspace_layout":
          return { cssWidth: window.innerWidth, cssHeight: window.innerHeight };
        default:
          return undefined;
      }
    });
    await import("./main");
    window.dispatchEvent(new Event("DOMContentLoaded"));
    await vi.waitFor(() => expect(document.querySelectorAll("#clip-list .clip-item")).toHaveLength(5));

    const rows = () => Array.from(document.querySelectorAll<HTMLElement>("#clip-list .clip-item"));
    const list = document.getElementById("clip-list")!;
    HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
      const index = rows().indexOf(this);
      if (index >= 0) {
        return {
          left: 0, top: 100 + index * 50, right: 400, bottom: 150 + index * 50,
        } as DOMRect;
      }
      if (this.id === "clip-list") {
        return { left: 0, top: 100, right: 400, bottom: 600 } as DOMRect;
      }
      return { left: 0, top: 0, right: 400, bottom: 540 } as DOMRect;
    };

    rows()[0].dispatchEvent(new MouseEvent("pointerdown", { button: 0, bubbles: true, clientX: 20, clientY: 110 }));
    list.dispatchEvent(new MouseEvent("pointermove", { bubbles: true, clientX: 60, clientY: 260 }));
    list.dispatchEvent(new MouseEvent("pointerup", { bubbles: true }));

    expect(rows().map((row) => row.getAttribute("aria-selected")))
      .toEqual(["true", "true", "true", "true", "false"]);
    expect(document.querySelectorAll("#clip-list .selection-checkbox")).toHaveLength(5);
    expect(commandCalls("paste_located_clip")).toHaveLength(0);
  });

  it("routes one Escape classification through the Drawer overlay controller", async () => {
    await import("./main");
    window.dispatchEvent(new Event("DOMContentLoaded"));
    await vi.waitFor(() => expect(document.querySelectorAll("#clip-list .clip-item")).toHaveLength(2));
    tauri.drawerOverlay.open = true;

    document.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));

    expect(tauri.drawerOverlay.close).toHaveBeenCalledOnce();
    expect(tauri.drawerOverlay.open).toBe(false);
    expect(commandCalls("hide_panel_command")).toHaveLength(0);
  });
});
