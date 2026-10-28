# Limitless Web App: Screen Map

Mapped 2026-10-28 by Claude in Tina's signed-in Chrome, at `https://app.limitless.ai`.

**Rules for this mapping:** navigation and settings only.
- I did not open any lifelog, transcript, chat, meeting or reminder.
- Content screens were captured only as low-resolution layout snapshots, and none of their text is recorded here.
- I made no changes: no export requested, nothing deleted, no setting toggled, no key created, rotated or deleted, and no connection made.
- The only clicks were sidebar navigation, opening and closing dialogs, and expanding the four Data Exports FAQ items.
- I closed the tab afterwards.

**Not covered:** the **iPhone app**. That is where pairing, sync status, battery, firmware, recording controls and Pendant settings presumably live. Browser tools can't reach it, so screenshots from Tina are needed for that part.

---

## 1. Navigation structure

```
Sidebar
├─ Ask Limitless AI        chat over your recordings
├─ Reminders               AI-extracted to-dos
├─ Lifelog                 day timeline of recorded conversations
├─ Meetings                calendar-linked meetings
├─ Integrations
│   ├─ Google              Contacts + Tasks (OAuth)
│   ├─ ChatGPT             MCP connector instructions
│   ├─ Claude              MCP connector instructions
│   ├─ Cursor              MCP install link
│   └─ Obsidian            third-party sync plugin link
├─ Account
│   └─ Data Exports
├─ Help
└─ Account menu
    Changelog · Feedback · Slack community · Google Settings ·
    Download Limitless · Onboarding (2/5) · Settings · Developers ·
    Pendant Orders · [email] · Sign out
```

## 2. Screens and features

| Screen | What it does (as observed) | Replacement implication | Priority |
|---|---|---|---|
| **Lifelog** (`/r/YYYY/MM/DD` day view) | A day timeline ("Today · <date>") with date navigation and a calendar picker. Each conversation is a card with a time, an AI-generated title, a short AI summary and a **Copy Markdown** button. An **Ask AI** side panel can be hidden. Entries were present for today, so the Pendant is **recording and syncing right now**. | Core v1 needs: split audio into segments (silence gaps plus time), a day timeline, a transcript per segment, and a Markdown export per segment. **AI titles and summaries are a later feature** (local LLM, e.g. llama.cpp) and must link back to the transcript and audio. | **v1 core** (titles and summaries later) |
| **Transcript detail** | **Not inspected** under the mapping rules. | Assume: a timestamped transcript with speaker labels. The export JSON will show the real structure. | v1 |
| **Ask Limitless AI** | A chat page with a "New Chat" button, a history toggle, 4 suggested-prompt chips, and an input box labelled "Ask about anything you've said or heard." | v1 equivalent: **keyword search (SQLite FTS5) that jumps to the matching audio**. Answering questions in natural language with a local LLM over the archive comes later. | Search in v1, Q&A later |
| **Reminders** | AI-extracted to-dos grouped by day (Today, Yesterday…). Each has a checkbox plus **Reject** and **Accept** buttons. There are also a "New" button and a "…" menu. Accepted items can go to Google Tasks if it is connected. | A later feature: action-item extraction by a local LLM, with accept/reject. It must not get in the way of capture. | Later |
| **Meetings** | A calendar-based day view with date navigation and a "…" menu for showing more calendars and filters. It showed "No Events", and Google is not connected. | Low value for Tina today. Skip in v1. | Skip |
| **Integrations: Claude / ChatGPT / Cursor** | Each shows the MCP server URL `https://api.limitless.ai/mcp` and how to add it. ChatGPT requires paid plans and developer mode. | Tina's AI tools can query Limitless today. A replacement could offer a **local MCP server over the local archive**. Connecting it to a cloud AI would send content off the machine, which is a privacy and PHI decision for Tina. | Optional later |
| **Integrations: Google** | Google Contacts (shows meeting participants' names and avatars, read-only) and Google Tasks (receives accepted reminders). Both are **Not Connected**. | Nothing to migrate. | Skip |
| **Integrations: Obsidian** | A link to a third-party plugin ("not developed by or affiliated with Limitless") that writes lifelogs into daily Markdown files. | A replacement that writes **one Markdown file per day** into a folder works with Obsidian at no extra cost. | v1 (cheap) |
| **Data Exports** | See §3. | Phase 0 depends on it. | **Now** |
| **Settings** (dialog) | **Account Deletion** (a red "Delete Account…" button). **Language** (English). **Lockdown**: end-to-end encryption of chosen meetings with a separate password, showing "No Password Set." | **Do not delete the account** until the archive is verified, and not before the final export. Since no Lockdown password is set, [I] no meetings should be locked and unreadable in the export. Confirm this in the export. | Note |
| **Developers** (dialog) | API settings with a link to the documentation. Keys "do not expire" and can be rotated or deleted. **Two API keys already exist**, created about 128 and about 245 days ago (values masked; not recorded here). | (a) The API export channel may not need a new key, **if** Tina still has one of these keys saved somewhere. (b) Two long-lived keys can read, and through the API delete, her lifelogs. **After** the archive is verified, Tina may want to work out what uses them and revoke any that are unused. Her decision; nothing was changed. | Phase 0 |
| **Pendant Orders** (dialog) | "There are no pendant orders associated with" this account's email (0). | [I] The Pendant may have been bought under a different email, or given as a gift. It only matters for warranty or support questions. | Note |
| **Account menu: other items** | Changelog, Feedback, Slack community, Google Settings, Download Limitless (desktop apps), Onboarding checklist (2/5). | Not explored. They are not needed for the replacement. | — |

## 3. Data Exports: what the page says (evidence for Phase 0)

- **Scope:** "Includes Lifelogs, meetings, chats, user preferences, and more", with an optional **Include audio files** checkbox.
- **Time range:** the export covers only data recorded up to the moment of the request. The page suggests **pausing recording before requesting an export**.
- **Duration:** a full export with audio "may take 30-90 minutes," and an email is sent when it is ready.
- **Size:** "could be tens of GBs." TinaUltra99 has about 1,231 GB free, so space is not a constraint.
- **Format:** **JSON plus OGG.** This confirms the verifier should check Ogg/Opus files and JSON.
- **Date pickers:** From/To, defaulting to 10/01/2026–10/28/2026.
  - [U] The earliest date of Tina's data is unknown, so set "From" back to when she first used the Pendant.
  - The plan's one-month ranges fit this form.
- **Current and past exports:** "**No data exports yet.**" Phase 0 has not started.

## 4. Gaps this map leaves (needs the iPhone app or the export)

- How the iPhone app shows **sync status or pending recordings**. Phase 0 step 2 needs this before any transition.
- Pendant settings: battery, **firmware version**, recording on/off, LED, and any "unpair" or "reset" options (whether a soft unpair exists matters for D1).
- The transcript structure, speaker labels and timestamps. **Read these from the first export's JSON instead of opening personal content.**
- The Help center and Changelog (Changelog might mention firmware or shutdown news; not opened).
