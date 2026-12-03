"""Telegram bot: send a photo (or several, or a text) of a meal, get calories and macros back.

Long polling over plain aiohttp (no public URL, no extra dependency). Everything user-tunable
(token, allowed IDs, auto-save, session window) is read through a `cfg()` callable on every use,
so changes made in the Settings UI apply immediately; token/enabled changes need `apply()`.
"""
import asyncio
import html
import json
import logging
import time
import traceback

import aiohttp

from datetime import datetime
from pathlib import Path

from . import advisor, food, intent, visuals
from .llm import LLMError

log = logging.getLogger("atomhealth.bot")
API = "https://api.telegram.org"
ALBUM_WAIT = 1.5          # seconds to collect the photos of one Telegram album
MAX_FILE = 15 * 1024 * 1024
POLL_TIMEOUT = 25
SWEEP_EVERY = 15
EDIT_WAIT = 600           # seconds after tapping ✏️ Edit during which the next text message corrects that meal

HELP = ("<b>AtomHealth food bot</b>\n"
        "📸 Send a photo of your meal (add a caption like “200 g rice, homemade” for accuracy).\n"
        "➕ Send more photos or a note within a few minutes to add them to the same meal.\n"
        "✍️ Or just describe it: “2 eggs and toast”.\n"
        "💬 Everything below also works in plain words: “what did I eat today?”, “delete the potato”, "
        "“the rice was 150 g”, “what should I eat for dinner?”.\n\n"
        "/today – today's dishes with kcal, calculation, statistics and the day's advice\n"
        "/history – meals of the last 12 hours\n"
        "✏️ Tap Edit on a meal, then say what it really was – correct that meal (last 12 h)\n"
        "/edit <#> <what it really was> – the same by meal number\n"
        "/delete <#> – delete a meal (last 12 h)\n"
        "/advice – coaching tip for today\n"
        "/week – weekly review and calorie-target check\n"
        "/ask <question> – ask the coach about your diet\n"
        "/undo – delete the last meal with its photos and data\n"
        "/weight – your latest weight\n"
        "/help – this message")


class TelegramError(Exception):
    def __init__(self, msg, code=None):
        super().__init__(msg)
        self.code = code


class TgApi:
    """Minimal Telegram Bot API client."""

    def __init__(self, token, base=API):
        self.token, self.base, self._http = token, base, None

    async def start(self):
        self._http = aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=POLL_TIMEOUT + 20))

    async def close(self):
        if self._http:
            await self._http.close()

    async def call(self, method, **params):
        params.pop("visuals", None)           # drawn by the phone app only; Telegram gets the text
        async with self._http.post(f"{self.base}/bot{self.token}/{method}", json=params) as r:
            data = await r.json(content_type=None)
        if not data.get("ok"):
            raise TelegramError(data.get("description", "Telegram error"), data.get("error_code"))
        return data["result"]

    async def download(self, file_id) -> bytes:
        info = await self.call("getFile", file_id=file_id)
        if (info.get("file_size") or 0) > MAX_FILE:
            raise food.AnalysisError("that file is too large (15 MB max)")
        async with self._http.get(f"{self.base}/file/bot{self.token}/{info['file_path']}") as r:
            r.raise_for_status()
            return await r.read()


def esc(s):
    return html.escape(str(s), quote=False)


def kcal_fmt(v):
    return f"{v:,.0f}"


def render_meal(analysis, status, day_kcal, target, bar=False):
    """HTML message for a meal. day_kcal = today's total including this meal. bar = add the text bar (Telegram)."""
    t = analysis["totals"]
    mt = analysis["meal_type"]
    head = f"🍽 <b>{esc(mt.capitalize() if mt != 'unknown' else 'Meal')}</b> · <b>{kcal_fmt(t['kcal'])} kcal</b>"
    lines = [head, ""]
    for i in analysis["items"]:
        g = f" — {i['grams']:.0f} g" if i["grams"] else ""
        lines.append(f"• {esc(i['name'])}{g} · {kcal_fmt(i['kcal'])} kcal")
    lines.append("")
    lines.append(f"P {t['protein_g']:.0f} g · C {t['carbs_g']:.0f} g · F {t['fat_g']:.0f} g"
                 + (f" · fibre {t['fiber_g']:.0f} g" if t["fiber_g"] else ""))
    conf = f"Confidence {analysis['confidence'] * 100:.0f}%"
    lines.append(f"<i>{conf}" + (f" — {esc(analysis['notes'])}" if analysis["notes"] else "") + "</i>")
    day = f"Today: {kcal_fmt(day_kcal)}"
    if target:
        left = target - day_kcal
        day += (f" / {kcal_fmt(target)} kcal ({kcal_fmt(abs(left))} {'left' if left >= 0 else 'over'}) "
                + visuals.SIGN[visuals.status_for(day_kcal, target)])
    else:
        day += " kcal"
    lines += ["", day] + ([visuals.text_bar(day_kcal, target, visuals.status_for(day_kcal, target))] if bar and target else [])
    if status == "pending":
        lines += ["", "➕ Add photos or a note (e.g. “it was 300 g”) to refine this meal, then tap Save."]
    elif status == "confirmed":
        lines += ["", "✅ Saved"]
    else:
        lines += ["", "🗑 Discarded"]
    return "\n".join(lines)


def keyboard(meal_id, status):
    rows = []
    if status == "pending":
        rows.append([{"text": "✅ Save", "callback_data": f"save:{meal_id}"},
                     {"text": "🗑 Discard", "callback_data": f"del:{meal_id}"}])
    if status != "discarded":
        rows.append([{"text": "✏️ Edit", "callback_data": f"edit:{meal_id}"},
                     {"text": "💡 Advice", "callback_data": f"tip:{meal_id}"}])
    return {"inline_keyboard": rows}


class TelegramBot:
    def __init__(self, db, *, cfg, target_kcal, latest_weight, kv_get, kv_set, plan=lambda: {},
                 context=lambda meal=None: None, notify=lambda: None, api_factory=TgApi, api_base=API,
                 source="telegram"):
        self.db, self.cfg, self.plan, self.context, self.notify = db, cfg, plan, context, notify
        self.source = source    # tags the meals/advice this chat creates ("telegram" or "phone")
        self.target_kcal, self.latest_weight = target_kcal, latest_weight
        self.kv_get, self.kv_set = kv_get, kv_set
        self.api_factory, self.api_base = api_factory, api_base
        self.api = None
        self.state, self.username, self.error = "stopped", None, None
        self.last_update = 0
        self.contacts = {}      # unauthorised people who wrote to the bot: id -> {name, username, ts}
        self.sessions = {}      # chat_id -> {meal_id, msg_id, last}
        self._cards = {}        # meal_id -> [(chat_id, msg_id)]: the live cards that show this meal (newest last)
        self.editing = {}       # chat_id -> {meal_id, msg_id, ts}: ✏️ Edit was tapped, the next text corrects that meal
        self._tasks, self._albums, self._locks = set(), {}, {}
        self._main = self._sweeper = None

    # ---------- lifecycle ----------
    def status(self):
        return {"state": self.state, "username": self.username, "error": self.error,
                "last_update": self.last_update,
                "contacts": [{"id": i, **{k: v for k, v in c.items() if k != "replied"}} for i, c in sorted(self.contacts.items(), key=lambda x: -x[1]["ts"])]}

    async def apply(self):
        """(Re)start according to the current settings."""
        await self.stop()
        c = self.cfg()
        if not (c["enabled"] and c["token"]):
            self.error = None
            return
        self.api = self.api_factory(c["token"], self.api_base)
        await self.api.start()
        self.state, self.error = "starting", None
        self._main = asyncio.create_task(self._run())
        self._sweeper = asyncio.create_task(self._sweep_loop())

    async def stop(self):
        for t in (self._main, self._sweeper, *self._tasks):
            if t:
                t.cancel()
        for t in (self._main, self._sweeper, *list(self._tasks)):
            if t:
                try:
                    await t
                except (asyncio.CancelledError, Exception):
                    pass
        self._main = self._sweeper = None
        self._tasks.clear()
        for a in self._albums.values():
            if a.get("timer"):
                a["timer"].cancel()
        self._albums.clear()
        if self.api:
            await self.api.close()
            self.api = None
        self.state, self.username = "stopped", None

    def _scrub(self, text):
        tok = self.cfg().get("token")
        return str(text).replace(tok, "***") if tok else str(text)

    def _spawn(self, coro):
        t = asyncio.create_task(self._safe(coro))
        self._tasks.add(t)
        t.add_done_callback(self._tasks.discard)

    async def _safe(self, coro):
        try:
            await coro
        except asyncio.CancelledError:
            raise
        except Exception as e:
            # str(e) is empty for a bare TimeoutError and the like: name the type and where it was raised. No
            # exc_info: a full traceback would repeat the exception text unscrubbed (it can contain the bot token).
            frames = traceback.extract_tb(e.__traceback__)
            where = f" at {Path(frames[-1].filename).name}:{frames[-1].lineno} in {frames[-1].name}" if frames else ""
            log.warning("bot handler failed: %s: %s%s", type(e).__name__, self._scrub(e), where)

    async def _run(self):
        backoff = 2
        while True:
            try:
                if not self.username:
                    me = await self.api.call("getMe")
                    self.username = me.get("username")
                    self.state, self.error = "running", None
                offset = self.kv_get("tg_offset", 0)
                updates = await self.api.call("getUpdates", offset=offset, timeout=POLL_TIMEOUT,
                                              allowed_updates=["message", "callback_query"])
                self.state, self.error, backoff = "running", None, 2
                for u in updates:
                    offset = max(offset, u["update_id"] + 1)
                    self.last_update = int(time.time())
                    self._spawn(self.handle_update(u))
                if updates:
                    self.kv_set("tg_offset", offset)
            except asyncio.CancelledError:
                raise
            except TelegramError as e:
                if e.code in (401, 404):
                    self.state, self.error = "error", "Telegram rejected the bot token. Check it in Settings."
                    return
                self.state = "error"
                self.error = ("Another program is polling this bot (stop the other instance)."
                              if e.code == 409 else self._scrub(e))
                await asyncio.sleep(10 if e.code == 409 else backoff)
                backoff = min(backoff * 2, 30)
            except Exception as e:  # network trouble: keep trying
                self.state, self.error = "error", f"Connection problem: {self._scrub(e)}"
                await asyncio.sleep(backoff)
                backoff = min(backoff * 2, 30)

    # ---------- helpers ----------
    def _lock(self, chat_id):
        return self._locks.setdefault(chat_id, asyncio.Lock())

    def _allowed(self, user_id):
        return user_id in self.cfg()["allowed_ids"]

    def _status_of(self, meal_id):
        r = self.db.execute("SELECT status FROM meals WHERE id=?", (meal_id,)).fetchone()
        return r[0] if r else None

    def _session_open(self, s):
        return (s and time.time() - s["last"] < self.cfg()["session_minutes"] * 60
                and self._status_of(s["meal_id"]) == "pending")

    def _render_meal_row(self, meal_id):
        row = self.db.execute("SELECT raw_json, status, meal_type FROM meals WHERE id=?", (meal_id,)).fetchone()
        if not row:
            return None, None, None
        start = food.day_start()
        day = food.sum_meals(food.meals_between(self.db, start, start + 86400))["kcal"]
        analysis = json.loads(row["raw_json"])
        analysis["meal_type"] = row["meal_type"] or "unknown"
        if row["status"] == "pending":
            day += analysis["totals"]["kcal"]
        target = self.target_kcal()
        text = render_meal(analysis, row["status"], day, target, bar=self.source != "phone")
        return text, keyboard(meal_id, row["status"]), visuals.kcal_gauge(day, target)

    def _bars(self, vis):
        """Telegram cannot draw the phone's bars: their text version, as extra lines ("" in the phone chat)."""
        lines = visuals.text_bars(vis) if self.source != "phone" else ""
        return "\n" + lines if lines else ""

    def _eaten_today(self):
        start = food.day_start()
        return food.sum_meals(food.meals_between(self.db, start, start + 86400))["kcal"]

    async def _send(self, chat_id, text, **kw):
        return await self.api.call("sendMessage", chat_id=chat_id, text=text, parse_mode="HTML", **kw)

    async def _edit(self, chat_id, msg_id, text, markup=None, visuals=None):
        try:
            await self.api.call("editMessageText", chat_id=chat_id, message_id=msg_id, text=text,
                                parse_mode="HTML", reply_markup=markup or {"inline_keyboard": []},
                                **({"visuals": visuals} if visuals else {}))
        except TelegramError as e:
            if "not modified" not in str(e):
                raise

    async def _refresh_meal_message(self, chat_id, msg_id, meal_id):
        """Draw the meal on its card. Every other live card of the same meal is redrawn too, so a Save/Discard on one
        card never leaves a stale card with working-looking buttons behind."""
        text, kb, vis = self._render_meal_row(meal_id)
        if not text:
            return
        cards = self._cards.setdefault(meal_id, [])
        if (chat_id, msg_id) not in cards:
            cards.append((chat_id, msg_id))
        while len(self._cards) > 50:                    # bounded: only recent meals can be changed anyway
            self._cards.pop(next(iter(self._cards)))
        for cid, mid in list(cards):
            try:
                await self._edit(cid, mid, text, kb, vis)
            except TelegramError:
                if (cid, mid) != (chat_id, msg_id):
                    cards.remove((cid, mid))            # an old card that can no longer be edited: forget it
                else:
                    raise

    async def _retire_cards(self, meal_id, note, keep=None):
        """Turn the other cards of a meal into a one-line pointer to the newest one (no buttons)."""
        for card in list(self._cards.get(meal_id, [])):
            if card == keep:
                continue
            self._cards[meal_id].remove(card)
            try:
                await self._edit(card[0], card[1], note)
            except TelegramError:
                pass

    # ---------- updates ----------
    async def handle_update(self, u):
        if "callback_query" in u:
            return await self._on_callback(u["callback_query"])
        m = u.get("message")
        if not m or (m.get("chat") or {}).get("type") != "private":
            return
        chat_id, frm = m["chat"]["id"], m.get("from") or {}
        uid, text = frm.get("id"), (m.get("text") or "").strip()
        if not self._allowed(uid):
            prev = self.contacts.get(uid, {})
            self.contacts[uid] = {"name": " ".join(filter(None, [frm.get("first_name"), frm.get("last_name")])) or "?",
                                  "username": frm.get("username"), "ts": int(time.time()),
                                  "replied": prev.get("replied", 0)}
            while len(self.contacts) > 5:
                self.contacts.pop(min(self.contacts, key=lambda k: self.contacts[k]["ts"]))
            # The only thing a stranger gets is their own ID (to put in Settings): on /start, or at most
            # once every 10 minutes for any other message, so the bot cannot be used to spam.
            now = int(time.time())
            if text.startswith("/start") or now - self.contacts[uid]["replied"] > 600:
                self.contacts[uid]["replied"] = now
                await self._send(chat_id, f"This is a private bot. Your Telegram ID is <code>{uid}</code>.\n"
                                          "To use it, add that ID in AtomHealth → Settings → Telegram bot.")
            return
        wanted = self.editing.pop(chat_id, None)
        if wanted and time.time() - wanted["ts"] < EDIT_WAIT:
            if text and not text.startswith("/") and not (m.get("photo") or m.get("document")):
                await self._close_edit_prompt(chat_id, wanted, f"✏️ Editing #{wanted['meal_id']}: {esc(text[:200])}")
                return await self._edit_cmd(chat_id, f"{wanted['meal_id']} {text}")
            await self._close_edit_prompt(chat_id, wanted, f"Edit of #{wanted['meal_id']} cancelled.")
        if text.startswith("/"):
            head, _, args = text.partition(" ")
            return await self._command(chat_id, head.split("@")[0].lower(), frm.get("first_name"), args)
        if text and not (m.get("photo") or m.get("document")):
            if await self._plain_text(chat_id, text, frm.get("first_name")):
                return
        fid = None
        if m.get("photo"):
            fid = m["photo"][-1]["file_id"]
        elif (m.get("document") or {}).get("mime_type", "").startswith("image/"):
            fid = m["document"]["file_id"]
        caption = (m.get("caption") or text).strip()
        gid = m.get("media_group_id")
        sent = m.get("date") if isinstance(m.get("date"), int) else None   # when it was SENT, not when it reached us
        if fid and gid:
            key = (chat_id, gid)
            a = self._albums.setdefault(key, {"files": [], "caption": "", "timer": None, "ts": sent})
            a["files"].append(fid)
            a["ts"] = min(filter(None, [a["ts"], sent]), default=None)
            a["caption"] = a["caption"] or caption
            if a["timer"]:
                a["timer"].cancel()
            a["timer"] = asyncio.get_running_loop().call_later(ALBUM_WAIT, lambda: self._spawn(self._flush_album(key)))
        elif fid or caption:
            await self._process(chat_id, [fid] if fid else [], caption, ts=sent)

    async def _flush_album(self, key):
        a = self._albums.pop(key, None)
        if a:
            await self._process(key[0], a["files"], a["caption"], ts=a.get("ts"))

    def welcome_text(self, name=None):
        """Greeting with today's calorie limit, macros and what is left."""
        who = f", {esc(name)}" if name else ""
        p = self.plan() or {}
        if not p.get("kcal"):
            return (f"👋 Welcome{who}!\n"
                    "I don't have a daily calorie limit for you yet. Set your height in the dashboard (Settings) "
                    "and take a weight reading, and I'll work one out.\n\n" + HELP)
        goal = {"lose": "lose weight", "maintain": "maintain weight", "gain": "gain weight"}.get(p.get("goal"), "")
        start = food.day_start()
        eaten = food.sum_meals(food.meals_between(self.db, start, start + 86400))["kcal"]
        left = p["kcal"] - eaten
        lines = [f"👋 Welcome{who}!", "",
                 f"🎯 Your daily limit: <b>{kcal_fmt(p['kcal'])} kcal</b>" + (f" (goal: {goal})" if goal else "")]
        m = {x["key"]: x["g"] for x in p.get("macros", [])}
        if m:
            lines.append(f"Protein {m.get('protein', 0)} g · Carbs {m.get('carbs', 0)} g · Fat {m.get('fat', 0)} g")
        lines.append(f"Today so far: {kcal_fmt(eaten)} kcal → {kcal_fmt(abs(left))} {'left' if left >= 0 else 'over'}"
                     + self._bars(visuals.kcal_gauge(eaten, p["kcal"])))
        return "\n".join(lines) + "\n\n" + HELP

    async def _coach(self, chat_id, kind, question=None, meal=None, title=None, meal_id=None):
        """Send an LLM-written report (stats line computed in code + commentary from the model)."""
        note = await self._send(chat_id, "💭 Thinking…")
        try:
            snap = self.context(meal)
            if snap is None:
                return await self._edit(chat_id, note["message_id"], "I don't have enough data yet.")
            r = await advisor.report(kind, snap, question)
        except LLMError:
            return await self._edit(chat_id, note["message_id"],
                                    "⚠️ The AI model isn't reachable right now. Please try again in a minute.")
        bars = visuals.clean_all(r.get("bars"))
        # The headline's own bars already show today's calories and macros: a chart of the same is left out.
        charts = [n for n in r.get("visuals") or [] if not (bars and n in ("today", "ring", "macros"))]
        text = (f"{title}\n" if title else "") + esc(r["headline"]) + self._bars(bars) + "\n\n" + esc(r["text"])
        await self._edit(chat_id, note["message_id"], text,
                         visuals=(bars + visuals.build(charts, self.db, self.target_kcal(), self.plan()))[:visuals.MAX_VISUALS])
        advisor.save_advice(self.db, kind, r, question=question, meal_id=meal_id, source=self.source)
        self.notify()                                   # lets the dashboard show it right away

    def _meal_analysis(self, meal_id):
        row = self.db.execute("SELECT raw_json, meal_type FROM meals WHERE id=?", (meal_id,)).fetchone()
        return {**json.loads(row[0]), "meal_type": row[1] or "unknown"} if row else None

    async def _command(self, chat_id, cmd, name=None, args=""):
        if cmd == "/advice":
            return await self._coach(chat_id, "day", title="💡 <b>Today's advice</b>")
        if cmd == "/week":
            return await self._coach(chat_id, "week", title="📊 <b>Weekly review</b>")
        if cmd == "/ask":
            if not args.strip():
                return await self._send(chat_id, "Ask me something, e.g. <code>/ask what should I eat for dinner?</code>")
            return await self._coach(chat_id, "ask", question=args.strip()[:500])
        if cmd == "/start":
            kcal = (self.plan() or {}).get("kcal")
            return await self._send(chat_id, self.welcome_text(name),
                                    visuals=visuals.kcal_gauge(self._eaten_today(), kcal) if kcal else None)
        if cmd == "/help":
            return await self._send(chat_id, HELP)
        if cmd == "/today":
            return await self._send(chat_id, self._today_text(), visuals=self._today_visuals())
        if cmd == "/history":
            return await self._send(chat_id, self._history_text())
        if cmd == "/delete":
            return await self._delete_cmd(chat_id, args)
        if cmd == "/edit":
            return await self._edit_cmd(chat_id, args)
        if cmd == "/undo":
            r = food.last_meal(self.db, self.source)
            if not r:
                return await self._send(chat_id, "Nothing to undo.")
            dropped = advisor.purge_for_meal(self.db, r["id"], r["ts"])   # advice that counted this meal
            food.delete_meal(self.db, r["id"])            # meal, items and photos are gone for good
            s = self.sessions.get(chat_id)
            if s and s["meal_id"] == r["id"]:
                self.sessions.pop(chat_id)
                try:
                    await self._edit(chat_id, s["msg_id"], "🗑 Deleted.")
                except TelegramError:
                    pass
            self.notify()
            bal = self._balance_line() + self._bars(self._balance_visuals())
            note = f"\n🧹 Removed {dropped} advice message(s) that included it. /advice makes a fresh one." if dropped else ""
            return await self._send(chat_id, f"🗑 Deleted {esc((r['meal_type'] or 'meal'))} ({kcal_fmt(r['kcal'])} kcal) "
                                             f"with its photos and data.\n{bal}{note}", visuals=self._balance_visuals())
        if cmd == "/weight":
            w = self.latest_weight()
            if not w:
                return await self._send(chat_id, "No weight reading yet.")
            return await self._send(chat_id, f"⚖️ <b>{w[0]:.1f} kg</b> · {time.strftime('%d %b %H:%M', time.localtime(w[1]))}")
        await self._send(chat_id, "Unknown command. /help")

    async def _plain_text(self, chat_id, text, name):
        """Every command in plain words. Returns True when handled; False means 'treat it as a meal'."""
        meals = [{"id": r["id"], "time": time.strftime("%H:%M", time.localtime(r["ts"])),
                  "dishes": ", ".join(d["name"] for d in food.meal_dishes(self.db, r["id"])) or "meal",
                  "kcal": round(r["kcal"] or 0)} for r in food.recent_meals(self.db)]
        try:
            r = await intent.classify(text, meals, open_session=bool(self._session_open(self.sessions.get(chat_id))))
        except LLMError:
            r = intent.fallback(text)
        kind = r["intent"]
        if kind == "log":
            return False
        if kind == "ask":
            await self._coach(chat_id, "ask", question=text[:500])
        elif kind in ("delete", "edit"):
            if r["meal_id"] is None:
                await self._send(chat_id, "Which meal? I could not tell.\n\n" + self._history_text())
            elif kind == "edit":
                await self._edit_cmd(chat_id, f"{r['meal_id']} {r['text'] or text}")
            else:
                await self._confirm_delete(chat_id, r["meal_id"])
        else:
            await self._command(chat_id, "/" + kind, name)
        return True

    async def _confirm_delete(self, chat_id, meal_id):
        """Deleting from free text is guessed from words, so ask before anything is removed."""
        row, err, _ = self._editable(str(meal_id))
        if err:
            return await self._send(chat_id, err)
        await self._send(chat_id, f"Delete <b>#{row['id']}</b> {self._dishes(row['id'])} ({kcal_fmt(row['kcal'])} kcal)?",
                         reply_markup={"inline_keyboard": [[{"text": "🗑 Yes, delete", "callback_data": f"xdel:{row['id']}"},
                                                             {"text": "Keep it", "callback_data": f"keep:{row['id']}"}]]})

    def _balance_visuals(self):
        return visuals.kcal_gauge(self._eaten_today(), self.target_kcal())

    def _balance_line(self):
        start = food.day_start()
        eaten = food.sum_meals(food.meals_between(self.db, start, start + 86400))["kcal"]
        tgt = self.target_kcal()
        bal = f"Today: {kcal_fmt(eaten)}"
        if tgt:
            left = tgt - eaten
            return bal + f" / {kcal_fmt(tgt)} kcal ({kcal_fmt(abs(left))} {'left' if left >= 0 else 'over'})"
        return bal + " kcal"

    def _dishes(self, meal_id, width=28):
        names = [d["name"] if len(d["name"]) <= width else d["name"][:width - 1].rstrip() + "…"
                 for d in food.meal_dishes(self.db, meal_id)]
        return ", ".join(esc(n) for n in names) or "meal"

    def _today_text(self):
        """Dishes with kcal, the day's calculation and statistics, and the day's advice (if still valid)."""
        start = food.day_start()
        rows = food.meals_between(self.db, start, start + 86400)
        pending = food.meals_between(self.db, start, start + 86400, "pending")
        if not rows and not pending:
            return "Nothing logged today yet. Send me a photo of your meal 📸"
        lines = ["📅 <b>Today</b>"]
        for r in rows:
            lines.append(f"• {time.strftime('%H:%M', time.localtime(r['ts']))} "
                         f"{esc((r['meal_type'] or 'meal').capitalize())} — {self._dishes(r['id'])} · {kcal_fmt(r['kcal'])} kcal")
        t = food.sum_meals(rows)
        lines.append(f"\n<b>{kcal_fmt(t['kcal'])} kcal</b> · P {t['protein_g']:.0f} g · "
                     f"C {t['carbs_g']:.0f} g · F {t['fat_g']:.0f} g · fibre {t['fiber_g']:.0f} g")
        tgt = self.target_kcal()
        if tgt:
            left = tgt - t["kcal"]
            lines.append(f"Target {kcal_fmt(tgt)} kcal → {kcal_fmt(abs(left))} {'left' if left >= 0 else 'over'}")
        p = self.plan() or {}
        macro = {m["key"]: m["g"] for m in p.get("macros", [])}
        if macro:
            lines.append(f"Targets: P {macro.get('protein', 0):.0f} g · C {macro.get('carbs', 0):.0f} g · "
                         f"F {macro.get('fat', 0):.0f} g" + (f" · fibre {p['limits']['fiber_g']:.0f} g" if (p.get("limits") or {}).get("fiber_g") else ""))
        bars = self._bars(self._today_visuals())
        if bars:
            lines.append(bars)
        if pending:
            lines.append(f"\n⏳ {len(pending)} meal(s) waiting for Save (not counted).")
        day = next((a for a in advisor.feed(self.db)["today"] if a["kind"] == "day"), None)
        lines.append("\n💡 <b>Advice</b>\n" + (esc(day["headline"]) + "\n" + esc(day["text"])[:1500] if day
                                              else "None for the current meals yet. /advice writes one."))
        return "\n".join(lines)

    def _today_visuals(self):
        return visuals.build(["today"], self.db, self.target_kcal(), self.plan())

    def _history_text(self):
        rows = food.recent_meals(self.db)
        if not rows:
            return "No meals in the last 12 hours."
        lines = ["🕑 <b>Last 12 hours</b>"]
        for r in rows:
            flag = " ⏳" if r["status"] == "pending" else ""
            lines.append(f"<b>#{r['id']}</b> {time.strftime('%H:%M', time.localtime(r['ts']))} "
                         f"{esc((r['meal_type'] or 'meal').capitalize())} — {self._dishes(r['id'])} · {kcal_fmt(r['kcal'])} kcal{flag}")
        lines += ["", "<code>/edit &lt;#&gt; what it really was</code>   <code>/delete &lt;#&gt;</code>",
                  "Only meals from the last 12 hours can be changed."]
        return "\n".join(lines)

    def _editable(self, args):
        """(meal row, rest of the arguments) or (None, error text)."""
        head, _, rest = args.strip().partition(" ")
        try:
            mid = int(head.lstrip("#"))
        except ValueError:
            return None, "Give the meal number from /history, e.g. <code>/delete 12</code>.", ""
        row = self.db.execute("SELECT * FROM meals WHERE id=? AND status!='discarded'", (mid,)).fetchone()
        if not row:
            return None, f"No meal #{mid}. See /history.", ""
        if time.time() - row["ts"] > food.EDIT_WINDOW_SECS:
            return None, f"Meal #{mid} is older than 12 hours and can no longer be changed.", ""
        return row, None, rest.strip()

    def _forget_session(self, chat_id, meal_id):
        for cid, s in list(self.sessions.items()):
            if s["meal_id"] == meal_id:
                self.sessions.pop(cid)

    async def _delete_cmd(self, chat_id, args):
        row, err, _ = self._editable(args)
        if err:
            return await self._send(chat_id, err)
        dropped = advisor.purge_for_meal(self.db, row["id"], row["ts"])
        dishes = self._dishes(row["id"])
        food.delete_meal(self.db, row["id"])
        self._forget_session(chat_id, row["id"])
        self.notify()
        note = "\n🧹 The advice that included it was removed. /advice makes a fresh one." if dropped else ""
        bv = self._balance_visuals()
        await self._send(chat_id, f"🗑 Deleted #{row['id']} ({dishes}, {kcal_fmt(row['kcal'])} kcal).\n"
                                  f"{self._balance_line()}{self._bars(bv)}{note}", visuals=bv)

    async def _edit_cmd(self, chat_id, args):
        row, err, text = self._editable(args)
        if err:
            return await self._send(chat_id, err)
        if not text:
            return await self._send(chat_id, f"Say what it really was, e.g. <code>/edit {row['id']} 150 g mashed potato with butter</code>")
        note = await self._send(chat_id, "🔍 Re-calculating…")
        try:
            await food.reanalyze_meal(self.db, row["id"], text[:500])
        except (food.AnalysisError, LLMError) as e:
            return await self._edit(chat_id, note["message_id"], f"⚠️ Could not change it: {esc(e)}")
        advisor.purge_for_meal(self.db, row["id"], row["ts"])   # day advice was based on the old numbers
        self.notify()
        msg, kb, vis = self._render_meal_row(row["id"])
        # The updated card is now the meal's one live card: older cards would show the old numbers with working buttons.
        await self._retire_cards(row["id"], "↪️ Updated below.")
        self._cards.setdefault(row["id"], []).append((chat_id, note["message_id"]))
        s = self.sessions.get(chat_id)
        if s and s["meal_id"] == row["id"]:
            s["msg_id"] = note["message_id"]
        await self._edit(chat_id, note["message_id"], f"✏️ <b>Updated #{row['id']}</b>\n\n{msg}", kb, vis)

    async def _ask_edit(self, chat_id, meal_id):
        """✏️ Edit on a meal card: ask what to change; the next text message in this chat corrects exactly this meal."""
        row, err, _ = self._editable(str(meal_id))
        if err:
            return await self._send(chat_id, err)
        old = self.editing.pop(chat_id, None)
        if old:
            await self._close_edit_prompt(chat_id, old, f"Edit of #{old['meal_id']} cancelled.")
        sent = await self._send(
            chat_id, f"✏️ <b>Edit #{row['id']}</b> — {self._dishes(row['id'])} ({kcal_fmt(row['kcal'])} kcal)\n"
                     "Tell me what to change, e.g. “the rice was 150 g” or “add a spoon of olive oil”.",
            reply_markup={"inline_keyboard": [[{"text": "Cancel", "callback_data": f"xedit:{row['id']}"}]]})
        self.editing[chat_id] = {"meal_id": row["id"], "msg_id": sent["message_id"], "ts": time.time()}

    async def _close_edit_prompt(self, chat_id, wanted, text):
        """The edit question loses its Cancel button once it is answered or dropped."""
        try:
            await self._edit(chat_id, wanted["msg_id"], text)
        except TelegramError:
            pass

    async def _on_callback(self, cq):
        if not self._allowed((cq.get("from") or {}).get("id")):
            return
        msg = cq.get("message") or {}
        chat_id, msg_id = (msg.get("chat") or {}).get("id"), msg.get("message_id")
        try:
            action, mid = (cq.get("data") or "").split(":")
            mid = int(mid)
        except ValueError:
            return await self.api.call("answerCallbackQuery", callback_query_id=cq["id"])
        if action in ("xdel", "keep"):
            await self.api.call("answerCallbackQuery", callback_query_id=cq["id"])
            if action == "keep":
                return await self._edit(chat_id, msg_id, "👍 Kept.")
            await self._edit(chat_id, msg_id, "✅ Confirmed.")
            return await self._delete_cmd(chat_id, str(mid))
        if action == "edit":
            await self.api.call("answerCallbackQuery", callback_query_id=cq["id"])
            return await self._ask_edit(chat_id, mid) if chat_id else None
        if action == "xedit":
            await self.api.call("answerCallbackQuery", callback_query_id=cq["id"])
            w = self.editing.get(chat_id)
            if w and w["msg_id"] == msg_id:
                self.editing.pop(chat_id)
            return await self._edit(chat_id, msg_id, f"Edit of #{mid} cancelled.")
        if action == "tip":
            await self.api.call("answerCallbackQuery", callback_query_id=cq["id"], text="Thinking…")
            meal = self._meal_analysis(mid)
            if meal and chat_id:
                self._spawn(self._coach(chat_id, "meal", meal=meal, meal_id=mid, title="💡 <b>Advice for this meal</b>"))
            return
        cur = self._status_of(mid)
        if cur != "pending":
            toast = "Already " + (cur or "gone")
        else:
            food.set_status(self.db, mid, "confirmed" if action == "save" else "discarded")
            if action != "save":
                m = self.db.execute("SELECT ts FROM meals WHERE id=?", (mid,)).fetchone()
                if m:
                    advisor.purge_for_meal(self.db, mid, m["ts"])
            toast = "Saved ✓" if action == "save" else "Discarded"
            s = self.sessions.get(chat_id)
            if s and s["meal_id"] == mid:
                self.sessions.pop(chat_id)
        await self.api.call("answerCallbackQuery", callback_query_id=cq["id"], text=toast)
        self.notify()
        if chat_id and msg_id:
            await self._refresh_meal_message(chat_id, msg_id, mid)

    async def _process(self, chat_id, file_ids, caption, ts=None):
        async with self._lock(chat_id):
            note = await self._send(chat_id, "🔍 Analysing…")
            await self.api.call("sendChatAction", chat_id=chat_id, action="typing")
            try:
                photos = [await self.api.download(f) for f in file_ids]
                s = self.sessions.get(chat_id)
                extending = bool(self._session_open(s))
                same = food.meal_with_same_photos(self.db, photos)
                if same is not None and (caption or "").strip():   # a new note on the same photo is a real edit
                    had = self.db.execute("SELECT caption FROM meals WHERE id=?", (same,)).fetchone()[0] or ""
                    if caption.strip() not in had:
                        same = None
                if same is not None:            # the same photo again: show the meal it is already in, log nothing new
                    self.sessions[chat_id] = {"meal_id": same, "msg_id": note["message_id"], "last": time.time()}
                    # The earlier card of this meal (the first reply, perhaps delayed) would otherwise sit next to this
                    # one, both acting on the same single meal: keep one live card, the newest.
                    await self._retire_cards(same, "↪️ Same photo again: this meal is shown in the message below.",
                                             keep=(chat_id, note["message_id"]))
                    await self._refresh_meal_message(chat_id, note["message_id"], same)
                    return
                if extending:
                    meal_id = s["meal_id"]
                    await food.extend_meal(self.db, meal_id, photos, caption)
                else:
                    analysis = await food.analyze_meal(photos, caption)
                    if not analysis["is_food"]:
                        return await self._edit(chat_id, note["message_id"],
                                                "🤔 I couldn't find any food there. Send a photo of your meal "
                                                "or describe what you ate.")
                    meal_id = food.store_meal(self.db, analysis, photos=photos, caption=caption, ts=ts, source=self.source)
                if extending and s.get("msg_id"):  # old message loses its buttons, the new one carries them
                    await self._retire_cards(meal_id, "↪️ Updated below.", keep=(chat_id, note["message_id"]))
                    try:
                        await self._edit(chat_id, s["msg_id"], "↪️ Updated below.")
                    except TelegramError:
                        pass
                self.sessions[chat_id] = {"meal_id": meal_id, "msg_id": note["message_id"], "last": time.time()}
                await self._refresh_meal_message(chat_id, note["message_id"], meal_id)
                self.notify()                           # dashboard History shows the meal right away
            except food.AnalysisError as e:
                await self._edit(chat_id, note["message_id"], f"⚠️ {esc(e)}")
            except LLMError:
                await self._edit(chat_id, note["message_id"],
                                 "⚠️ The AI model isn't reachable right now. Please try again in a minute.")
            except TelegramError as e:
                log.warning("telegram error: %s", self._scrub(e))
            except Exception as e:
                log.exception("meal processing failed")
                await self._edit(chat_id, note["message_id"], "⚠️ Something went wrong. Please try again.")

    async def _sweep_loop(self):
        while True:
            await asyncio.sleep(SWEEP_EVERY)
            try:
                await self.sweep()
                self._scheduled()
            except asyncio.CancelledError:
                raise
            except Exception as e:
                log.warning("sweep failed: %s", self._scrub(e))

    async def sweep(self):
        """End expired sessions; auto-save their meals when that setting is on."""
        c, now = self.cfg(), time.time()
        for chat_id, s in list(self.sessions.items()):
            if now - s["last"] < c["session_minutes"] * 60:
                continue
            self.sessions.pop(chat_id)
            if c["auto_save"] and self._status_of(s["meal_id"]) == "pending":
                food.set_status(self.db, s["meal_id"], "confirmed")
                await self._refresh_meal_message(chat_id, s["msg_id"], s["meal_id"])

    def _scheduled(self, now=None):
        """Once a day at the configured time: a daily summary (a weekly review on Sundays)."""
        c = self.cfg()
        if not c.get("daily_summary", True):
            return
        now = now or datetime.now()
        if now.strftime("%H:%M") < c.get("summary_time", "22:00"):
            return
        key = now.strftime("%Y-%m-%d")
        if self.kv_get("tg_last_summary") == key:
            return
        self.kv_set("tg_last_summary", key)       # first, so a slow model call can never double-send
        start = food.day_start(now.timestamp())
        kind = "week" if now.weekday() == 6 else "day"
        if kind == "day" and not food.meals_between(self.db, start, start + 86400):
            return                                  # nothing logged today: stay quiet
        title = "📊 <b>Weekly review</b>" if kind == "week" else "🌙 <b>Daily summary</b>"
        for uid in c["allowed_ids"]:
            self._spawn(self._coach(uid, kind, title=title))

    async def send_test(self):
        """Message every allowed chat; returns how many were reached."""
        sent = 0
        for uid in self.cfg()["allowed_ids"]:
            try:
                await self._send(uid, "✅ AtomHealth is connected. Send me a photo of your meal 📸")
                sent += 1
            except TelegramError:
                pass
        return sent
