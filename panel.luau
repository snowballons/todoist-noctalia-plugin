--!nonstrict
-- panel.luau
-- Declarative panel: filter tiles, quick capture, task list.
-- The circle button expands a Complete/Reopen + Not now pair under the task,
-- while clicking the task body toggles its description inline (if any).
local state = require("./lib/state.luau")
local dates = require("./lib/dates.luau")
local theme = require("./lib/theme.luau")
local uiOnboarding = require("./lib/ui_onboarding.luau")
local uiHelp = require("./lib/ui_help.luau")
local uiNav = require("./lib/ui_nav.luau")
local uiComposer = require("./lib/ui_composer.luau")

noctalia.setUpdateInterval(1000)

local PCOLOR = theme.PCOLOR
local MUTED = theme.MUTED
local DANGER = theme.DANGER
local ACTION_OPEN = theme.ACTION_OPEN
local ACTION_DO = theme.ACTION_DO
local ACTION_DISMISS = theme.ACTION_DISMISS

local client = state.new("panel")

local snap = {}
local open = false
local mode = "list" -- "list" | "projects" | "edit" | "help"
local highlightId = nil
local confirmDeleteId = nil -- task id awaiting a delete confirmation
local actionId = nil -- task id whose complete/reopen pair is expanded
local actionHover = nil -- nil | "do" | "dismiss"
local expandedDescId = nil -- task id whose description is expanded inline

local statusText = nil
local statusKind = nil -- nil | "ok" | "err" | "warn"

-- Search. Local matching runs on every keystroke against the cached views;
-- the server query is debounced because the client allows one command in
-- flight. `searchSent` is the query whose answer we already hold or await.
local SEARCH_DEBOUNCE_MS = 400
local SEARCH_LOCAL_MAX = 50
local searchText = ""
local searchKey = 0
local searchSent = nil
local searchPendingAt = nil

-- Undo state for task.complete. Captured before the row is removed so the
-- user has UNDO_TTL_MS to reverse the action via task.reopen.
-- Delete has no server-side restore, so undo is not offered for it.
local UNDO_TTL_MS = 5000
-- One shape for a single complete and for a batch: the ids to reopen, the title
-- when there is only one of them, and the deadline.
local undo = nil

-- Multi-select mode. The set is panel-local and never published; `selectedCount`
-- is kept alongside it so the footer does not recount on every render.
local selected = {}
local selectedCount = 0

-- Edit form. Every keystroke lands in `edit`, so re-seeding an input (which
-- needs a new key) never loses in-progress text.
local editId = nil
local edit = nil
local editKey = 0
local editErr = nil

-- Sub-task composer: the parent whose row has an open add-child input.
local subtaskParentId = nil
local subtaskText = ""
local subtaskKey = 0

-- Forward declaration: callbacks defined above render() below.
local render
local defaultsSummary
local enterSelect, exitSelect, completeSelected

local function setStatus(kind, text)
	statusKind = kind
	statusText = text
	if open then
		render()
	end
end

-- The composer owns Quick Add, the chip pickers and the token shortcuts. It
-- stays panel-local state (never published) and is rebuilt with this entry.
local composer = uiComposer.new({
	snap = function()
		return snap
	end,
	send = function(op, args)
		return client.send(op, args)
	end,
	busy = function()
		return client.busy()
	end,
	rerender = function()
		render()
	end,
	setStatus = setStatus,
	defaultsSummary = function()
		return defaultsSummary()
	end,
})

local function view()
	return snap.view or "today"
end

local function projectName(id)
	for _, p in ipairs(snap.projects or {}) do
		if p.id == id then
			return p.name
		end
	end
	return nil
end

-- ui.select is 0-based for both selectedIndex and the onChange value; the
-- panel keeps 1-based indices and converts at the boundary.
local function selIdx(raw, n)
	local i = tonumber(raw)
	if i == nil then
		return 1
	end
	i = math.floor(i)
	if i < 0 then
		return 1
	end
	if i < n then
		return i + 1
	end
	return n
end

local function errText(err)
	local kind = (type(err) == "table" and err.kind) or "server"
	local key = "err." .. tostring(kind)
	local s = noctalia.tr(key)
	-- todoist.tr falls back to the key itself when unknown
	if s == key then
		return noctalia.tr("err.server")
	end
	return s
end

-- ── search ─────────────────────────────────────────────────────
local function searchQuery()
	return noctalia.string.trim(((searchText or ""):gsub("%s+", " ")))
end

-- Every task the service has cached, de-duplicated across views.
local function searchCandidates()
	local seen, out = {}, {}
	for key, v in pairs(snap.views or {}) do
		if key ~= "search" and type(v) == "table" then
			for _, t in ipairs(v.tasks or {}) do
				if not seen[t.id] then
					seen[t.id] = true
					out[#out + 1] = t
				end
			end
		end
	end
	return out
end

local function localMatches(query)
	if query == "" then
		return {}
	end
	local scored = {}
	for _, t in ipairs(searchCandidates()) do
		local score = noctalia.fuzzyScore(query, t.content or "")
		if score ~= nil then
			scored[#scored + 1] = { t = t, score = score }
		end
	end
	table.sort(scored, function(a, b)
		return a.score > b.score
	end)
	local out = {}
	for i = 1, math.min(#scored, SEARCH_LOCAL_MAX) do
		out[i] = scored[i].t
	end
	return out
end

-- Server results for the current query first, then any local match the server
-- did not return (it searches all projects, the cache only what was opened).
local function searchResults(query)
	local out, seen = {}, {}
	local remote = snap.search
	local haveRemote = type(remote) == "table" and remote.query == query and type(remote.tasks) == "table"
	if haveRemote then
		for _, t in ipairs(remote.tasks) do
			if not seen[t.id] then
				seen[t.id] = true
				out[#out + 1] = t
			end
		end
	end
	for _, t in ipairs(localMatches(query)) do
		if not seen[t.id] then
			seen[t.id] = true
			out[#out + 1] = t
		end
	end
	return out, haveRemote
end

local function enterSearch()
	if client.busy() or mode == "search" then
		return
	end
	mode = "search"
	searchText = ""
	searchSent = nil
	searchPendingAt = nil
	searchKey = searchKey + 1
	actionId, actionHover = nil, nil
	expandedDescId = nil
	confirmDeleteId = nil
	-- 250 ms ticks give the debounce a clock without a timer API.
	noctalia.setUpdateInterval(250)
	render()
end

local function exitSearch()
	if mode ~= "search" then
		return
	end
	mode = "list"
	searchText = ""
	searchSent = nil
	searchPendingAt = nil
	noctalia.setUpdateInterval(1000)
	render()
end

local function sendSearch()
	local query = searchQuery()
	if query == "" or client.busy() then
		return
	end
	if client.send("tasks.search", { query = query }) then
		searchSent = query
		searchPendingAt = nil
		render()
	end
end

-- ── actions ─────────────────────────────────────────────────────
local function openUrl(url)
	if type(url) ~= "string" or url == "" then
		return
	end
	if noctalia.commandExists("xdg-open") then
		noctalia.runAsync({ "xdg-open", url })
	else
		noctalia.copyToClipboard(url, "text/plain")
		setStatus("ok", noctalia.tr("ui.panel.link_copied"))
	end
end

local function goView(key)
	if mode == "search" then
		searchText = ""
		searchSent = nil
		searchPendingAt = nil
		noctalia.setUpdateInterval(1000)
	end
	mode = "list"
	highlightId = nil
	actionId, actionHover = nil, nil
	expandedDescId = nil
	subtaskParentId = nil
	if client.send("tasks.fetch", { view = key }) then
		render()
	end
end

local function openProject(id)
	if mode == "search" then
		searchText = ""
		searchSent = nil
		searchPendingAt = nil
		noctalia.setUpdateInterval(1000)
	end
	mode = "list"
	highlightId = nil
	actionId, actionHover = nil, nil
	expandedDescId = nil
	subtaskParentId = nil
	if client.send("tasks.fetch", { view = "project", project_id = id }) then
		render()
	end
end

-- ── pieces ──────────────────────────────────────────────────────
local function header()
	return uiNav.header({
		busy = client.busy(),
		mode = mode,
		onSearch = function()
			if mode == "search" then
				exitSearch()
			else
				enterSearch()
			end
		end,
		selectMode = (mode == "select"),
		onSelect = function()
			if mode == "select" then
				exitSelect()
			else
				enterSelect()
			end
		end,
		onRefresh = function()
			if client.send("tasks.refresh", {}) then
				render()
			end
		end,
		onToggleHelp = function()
			if mode == "help" then
				mode = "list"
			else
				if mode == "edit" then
					editId = nil
					edit = nil
					editErr = nil
				end
				mode = "help"
			end
			render()
		end,
		onOpenSettings = function()
			noctalia.openSettings()
		end,
		onClose = function()
			panel.close()
		end,
	})
end

local function tiles()
	return uiNav.tiles({
		counts = snap.counts,
		mode = mode,
		activeView = view(),
		onSelectView = goView,
	})
end

local function nav()
	return uiNav.nav({
		mode = mode,
		activeView = view(),
		projectName = projectName,
		onSelectView = goView,
		onSelectProjects = function()
			mode = "projects"
			render()
		end,
	})
end

-- ── undo ────────────────────────────────────────────────────────
local function clearUndo()
	undo = nil
	render()
end

local function undoComplete()
	if undo == nil or client.busy() then
		return
	end
	local batch = undo
	undo = nil
	local sent
	if #batch.ids == 1 then
		sent = client.send("task.reopen", { id = batch.ids[1] })
	else
		sent = client.send("tasks.reopen_many", { ids = batch.ids })
	end
	if sent then
		render()
	end
end

-- ── selection ───────────────────────────────────────────────────
local function clearSelection()
	selected = {}
	selectedCount = 0
end

local function toggleSelected(id)
	id = tostring(id)
	if selected[id] then
		selected[id] = nil
		selectedCount = selectedCount - 1
	else
		selected[id] = true
		selectedCount = selectedCount + 1
	end
	render()
end

enterSelect = function()
	if client.busy() or mode ~= "list" or view() == "completed" then
		return
	end
	mode = "select"
	clearSelection()
	actionId, actionHover = nil, nil
	expandedDescId = nil
	subtaskParentId = nil
	render()
end

exitSelect = function()
	if mode ~= "select" then
		return
	end
	mode = "list"
	clearSelection()
	render()
end

-- Closing a parent closes its children, so a selected child of a selected
-- parent is left out: the command would be redundant and, on a retry, could
-- close a recurring task twice.
local function selectedIds()
	local byId = {}
	for _, t in ipairs(snap.tasks or {}) do
		byId[tostring(t.id)] = t
	end
	local ids = {}
	for id in pairs(selected) do
		local t = byId[id]
		local pid = (t ~= nil and t.parent_id ~= nil) and tostring(t.parent_id) or nil
		if pid == nil or not selected[pid] then
			ids[#ids + 1] = id
		end
	end
	table.sort(ids)
	return ids
end

completeSelected = function()
	if client.busy() or selectedCount == 0 then
		return
	end
	local ids = selectedIds()
	if #ids == 0 then
		return
	end
	if client.send("tasks.complete_many", { ids = ids }) then
		render()
	end
end

-- Complete a task, or reopen it when it is already closed. Both are
-- idempotent server-side; an unknown outcome is resolved by refreshing rather
-- than by guessing.
local function submitSubtask(parent)
	if client.busy() then
		return
	end
	local text = noctalia.string.trim(subtaskText)
	if text == "" then
		return
	end
	local args = { text = text, parent_id = tostring(parent.id) }
	-- Sending the project as well keeps the child in the parent's project even
	-- if the API's inheritance rules change; the section is left alone because
	-- the API rejects a section from another project.
	if type(parent.project_id) == "string" and parent.project_id ~= "" then
		args.project_id = parent.project_id
	end
	if client.send("task.create", args) then
		subtaskText = ""
		subtaskParentId = nil
		subtaskKey = subtaskKey + 1
		render()
	end
end

local function toggleSubtask(t)
	local id = tostring(t.id)
	if subtaskParentId == id then
		subtaskParentId = nil
	else
		subtaskParentId = id
		subtaskText = ""
		subtaskKey = subtaskKey + 1
	end
	actionId, actionHover = nil, nil
	render()
end

local function toggleTask(t)
	if client.busy() then
		return
	end
	local id = tostring(t.id)
	local op = (t.checked == true) and "task.reopen" or "task.complete"
	-- Capture the task for undo before the row disappears (complete only;
	-- delete has no server-side restore so undo is not offered for it).
	if op == "task.complete" then
		undo = { ids = { id }, content = t.content, expiry = noctalia.nowMs() + UNDO_TTL_MS }
	else
		-- Reopening cancels any pending undo for this task.
		undo = nil
	end
	-- Collapse the pair first: this destroys the pressed button (the same shape
	-- as the delete confirmation) instead of flipping an `enabled` prop under
	-- the pointer. The reply then removes the row.
	if client.send(op, { id = id }) then
		actionId = nil
		actionHover = nil
		expandedDescId = nil
		render()
	end
end

-- Delete is idempotent, so re-sending is safe; the panel leaves that to the
-- service and only issues the op once.
local function deleteNow(id)
	if client.busy() then
		return
	end
	highlightId = id
	if client.send("task.delete", { id = id }) then
		confirmDeleteId = nil
		actionId = nil
		actionHover = nil
		expandedDescId = nil
		render()
	end
end

local function requestDelete(t)
	if client.busy() then
		return
	end
	local id = tostring(t.id)
	if noctalia.getConfig("confirm_delete") == false then
		deleteNow(id)
		return
	end
	confirmDeleteId = id
	actionId = nil
	actionHover = nil
	expandedDescId = nil
	render()
end

local function confirmRow(t)
	return ui.row({
		gap = 6,
		align = "center",
		key = "del" .. tostring(t.id),
		paddingV = 4,
		fill = true,
	}, {
		ui.label({ text = noctalia.tr("ui.panel.delete.confirm", { content = t.content }), flexGrow = 1, maxLines = 2, color = DANGER }),
		ui.button({
			text = noctalia.tr("ui.panel.delete.yes"),
			variant = "destructive",
			controlSize = "sm",
			onClick = function()
				deleteNow(tostring(t.id))
			end,
		}),
		ui.button({
			text = noctalia.tr("ui.panel.delete.no"),
			variant = "ghost",
			controlSize = "sm",
			onClick = function()
				confirmDeleteId = nil
				render()
			end,
		}),
	})
end

local openEdit -- defined with the edit form below; the row's pencil calls it

local function setActionHover(kind)
	if actionHover == kind then
		return
	end
	actionHover = kind
	render()
end

-- Named, not a closure: a closure gets a fresh generated callback name on every
-- render, and the reconciler answers a renamed hover prop by closing the hover
-- session, so the pointer's later leave would never fire and the tint would
-- stick. A named handler keeps its name across renders, so the session stays
-- open and the leave edge arrives.
function onActionHover(state, key)
	local kind = nil
	if state == "true" then
		local prefix = key:sub(1, 2)
		kind = (prefix == "do" and "do") or (prefix == "no" and "dismiss") or nil
	end
	setActionHover(kind)
end

-- Select a row to reveal its pair; select it again (or Not now) to collapse.
local function toggleAction(t)
	local id = tostring(t.id)
	if actionId == id then
		actionId = nil
	else
		actionId = id
	end
	actionHover = nil
	confirmDeleteId = nil
	render()
end

local function actionBar(t, childCount)
	local id = tostring(t.id)
	local closed = t.checked == true
	-- Todoist closes sub-tasks along with their parent, so say so before the
	-- user presses the button.
	local doLabel = noctalia.tr(closed and "ui.panel.reopen" or "ui.panel.complete")
	if not closed and (childCount or 0) > 0 then
		doLabel = noctalia.tr("ui.panel.complete_subtasks", { count = childCount })
	end
	return ui.row({
		key = "aa" .. id,
		gap = 6,
		align = "center",
		paddingH = 6,
		paddingV = 2,
	}, {
		ui.button({
			key = "do" .. id,
			text = doLabel,
			variant = "primary",
			controlSize = "sm",
			onHover = "onActionHover",
			onClick = function()
				toggleTask(t)
			end,
		}),
		ui.button({
			key = "no" .. id,
			text = noctalia.tr("ui.panel.action.not_now"),
			variant = "ghost",
			controlSize = "sm",
			onHover = "onActionHover",
			onClick = function()
				actionId = nil
				actionHover = nil
				render()
			end,
		}),
	})
end

local function hasDescription(t)
	return type(t.description) == "string" and noctalia.string.trim(t.description) ~= ""
end

local function toggleDescription(t)
	if not hasDescription(t) then
		return
	end
	local id = tostring(t.id)
	if expandedDescId == id then
		expandedDescId = nil
	else
		expandedDescId = id
	end
	render()
end

local function descriptionBlock(t)
	local id = tostring(t.id)
	return ui.row({
		key = "desc" .. id,
		paddingH = 32,
		paddingV = 4,
		fill = true,
	}, {
		ui.label({
			text = t.description or "",
			color = MUTED,
			fontSize = 12,
			flexGrow = 1,
			wrap = true,
			maxLines = 50,
		}),
	})
end

local function taskRow(t, border, depth, orphan)
	local rowItems = {}

	local p = tonumber(t.p) or 4
	rowItems[#rowItems + 1] = ui.glyph({ name = "flag", size = 14, color = PCOLOR[p] or MUTED })
	local closed = t.checked == true
	if t.pending then
		-- Queued offline: there is no server id yet, so completing it would
		-- address a task Todoist has never heard of.
		rowItems[#rowItems + 1] = ui.glyph({ name = "clock", size = 14, color = MUTED })
	else
		rowItems[#rowItems + 1] = ui.button({
			key = "chk" .. tostring(t.id),
			glyph = closed and "circle-check" or "circle",
			variant = "ghost",
			controlSize = "sm",
			tooltip = noctalia.tr(closed and "ui.panel.reopen" or "ui.panel.complete"),
			onClick = function()
				toggleAction(t)
			end,
		})
	end

	local due = dates.formatDue(t.due)
	local metaParts = {}
	local pname = projectName(t.project_id)
	if pname then
		metaParts[#metaParts + 1] = pname
	end
	if due then
		metaParts[#metaParts + 1] = due.text
	end
	if tonumber(t.p) == 1 then
		metaParts[#metaParts + 1] = noctalia.tr("priority.p1")
	end
	-- A sub-task whose parent is not in this view (an overdue child, say) would
	-- otherwise look like an ordinary task sitting at the wrong level.
	if orphan then
		metaParts[#metaParts + 1] = noctalia.tr("ui.panel.subtask")
	end
	if t.pending then
		metaParts[#metaParts + 1] = noctalia.tr("ui.panel.pending")
	end
	if hasDescription(t) then
		local exp = expandedDescId == tostring(t.id)
		metaParts[#metaParts + 1] = exp and (noctalia.tr("ui.panel.edit.description") .. " ▴") or (noctalia.tr("ui.panel.edit.description") .. " ▾")
	end
	local sectionItems = {
		ui.label({ text = t.content, maxLines = 2 }),
	}
	if #metaParts > 0 then
		sectionItems[#sectionItems + 1] = ui.label({
			text = table.concat(metaParts, "  ·  "),
			fontSize = 11,
			color = (due and due.overdue) and DANGER or MUTED,
			maxLines = 1,
		})
	end
	rowItems[#rowItems + 1] = ui.column({ gap = 1, flexGrow = 1 }, sectionItems)

	rowItems[#rowItems + 1] = ui.button({
		key = "sub" .. tostring(t.id),
		glyph = "corner-down-right",
		variant = "ghost",
		controlSize = "sm",
		tooltip = noctalia.tr("ui.panel.subtask"),
		enabled = not client.busy() and not t.pending,
		onClick = function()
			toggleSubtask(t)
		end,
	})
	rowItems[#rowItems + 1] = ui.button({
		glyph = "external-link",
		variant = "ghost",
		controlSize = "sm",
		tooltip = noctalia.tr("ui.panel.open_in_todoist"),
		onClick = function()
			openUrl(t.url)
		end,
	})
	rowItems[#rowItems + 1] = ui.button({
		glyph = "link",
		variant = "ghost",
		controlSize = "sm",
		tooltip = noctalia.tr("ui.panel.copy_link"),
		onClick = function()
			noctalia.copyToClipboard(t.url or "", "text/plain")
			setStatus("ok", noctalia.tr("ui.panel.link_copied"))
		end,
	})
	rowItems[#rowItems + 1] = ui.button({
		glyph = "pencil",
		variant = "ghost",
		controlSize = "sm",
		tooltip = noctalia.tr("ui.panel.edit.open"),
		enabled = not client.busy() and not t.pending,
		onClick = function()
			openEdit(t)
		end,
	})
	rowItems[#rowItems + 1] = ui.button({
		glyph = "trash",
		variant = "ghost",
		controlSize = "sm",
		tooltip = noctalia.tr("ui.panel.delete.tooltip"),
		enabled = not client.busy() and not t.pending,
		onClick = function()
			requestDelete(t)
		end,
	})

	return ui.row({
		gap = 6,
		align = "center",
		key = "t" .. tostring(t.id),
		paddingV = 4,
		paddingH = 6 + 16 * (depth or 0),
		radius = 6,
		border = border,
		borderWidth = border and 1 or nil,
		onClick = function()
			toggleDescription(t)
		end,
	}, rowItems)
end

local function subtaskComposer(parent)
	local id = tostring(parent.id)
	return ui.row({
		key = "sub" .. id,
		gap = 6,
		align = "center",
		paddingH = 22,
		paddingV = 2,
	}, {
		ui.input({
			key = "subin" .. tostring(subtaskKey),
			value = "",
			placeholder = noctalia.tr("ui.panel.subtask_placeholder"),
			flexGrow = 1,
			controlSize = "sm",
			focus = true,
			onChange = function(v)
				subtaskText = v or ""
			end,
			onSubmit = function()
				submitSubtask(parent)
			end,
		}),
		ui.button({
			glyph = "plus",
			variant = "primary",
			controlSize = "sm",
			tooltip = noctalia.tr("ui.panel.subtask_add"),
			enabled = not client.busy(),
			onClick = function()
				submitSubtask(parent)
			end,
		}),
		ui.button({
			glyph = "x",
			variant = "ghost",
			controlSize = "sm",
			onClick = function()
				subtaskParentId = nil
				subtaskText = ""
				render()
			end,
		}),
	})
end

local function taskItem(t, depth, childCount, orphan)
	local id = tostring(t.id)
	local expanded = actionId == id
	local border = nil
	if expanded then
		if actionHover == "do" then
			border = ACTION_DO
		elseif actionHover == "dismiss" then
			border = ACTION_DISMISS
		else
			border = ACTION_OPEN
		end
	end
	local children = { taskRow(t, border, depth, orphan) }
	if expanded then
		children[#children + 1] = actionBar(t, childCount)
	end
	if subtaskParentId == id then
		children[#children + 1] = subtaskComposer(t)
	end
	if expandedDescId == id and hasDescription(t) then
		children[#children + 1] = descriptionBlock(t)
	end
	return ui.column({ key = "ti" .. id, gap = 3 }, children)
end

-- A row in select mode. Deliberately stripped down to the checkbox and the
-- text: offering edit/delete/link here would make a click ambiguous.
local function selectRow(t, depth)
	local id = tostring(t.id)
	local on = selected[id] == true
	local metaParts = {}
	local pname = projectName(t.project_id)
	if pname then
		metaParts[#metaParts + 1] = pname
	end
	local due = dates.formatDue(t.due)
	if due then
		metaParts[#metaParts + 1] = due.text
	end
	if t.parent_id ~= nil then
		metaParts[#metaParts + 1] = noctalia.tr("ui.panel.subtask")
	end
	local sectionItems = { ui.label({ text = t.content, maxLines = 2 }) }
	if #metaParts > 0 then
		sectionItems[#sectionItems + 1] = ui.label({
			text = table.concat(metaParts, "  ·  "),
			fontSize = 11,
			color = MUTED,
			maxLines = 1,
		})
	end
	return ui.row({
		key = "t" .. id,
		gap = 6,
		align = "center",
		paddingV = 4,
		paddingH = 6 + 16 * (depth or 0),
		radius = 6,
		border = on and ACTION_OPEN or nil,
		borderWidth = on and 1 or nil,
		onClick = function()
			toggleSelected(id)
		end,
	}, {
		ui.button({
			key = "chk" .. id,
			glyph = on and "circle-check" or "circle",
			variant = on and "secondary" or "ghost",
			controlSize = "sm",
			onClick = function()
				toggleSelected(id)
			end,
		}),
		ui.column({ gap = 1, flexGrow = 1 }, sectionItems),
	})
end

local function undoRow()
	if undo == nil then
		return nil
	end
	local text
	if undo.content ~= nil then
		text = noctalia.tr("ui.panel.undo.completed", { content = undo.content })
	else
		text = noctalia.tr("ui.panel.undo.completed_many", { count = #undo.ids })
	end
	return ui.row({
		key = "undo-row",
		gap = 6,
		align = "center",
		paddingV = 6,
		paddingH = 8,
		radius = 6,
		fill = "surface_container/0.35",
	}, {
		ui.label({
			text = text,
			flexGrow = 1,
			maxLines = 1,
			fontSize = 12,
		}),
		ui.button({
			text = noctalia.tr("ui.panel.undo.action"),
			variant = "secondary",
			controlSize = "sm",
			enabled = not client.busy(),
			onClick = undoComplete,
		}),
		ui.button({
			glyph = "x",
			variant = "ghost",
			controlSize = "sm",
			onClick = clearUndo,
		}),
	})
end

-- Rebuild the hierarchy from the flat view the API returns. A node is a root
-- when it has no parent or when its parent is not in this view, which matters
-- for filter views: an overdue child whose parent is not overdue must still
-- render (marked as a sub-task) instead of disappearing.
local MAX_INDENT_DEPTH = 3

local function taskTree(tasks)
	local byId, children, roots = {}, {}, {}
	for _, t in ipairs(tasks) do
		byId[tostring(t.id)] = t
	end
	for _, t in ipairs(tasks) do
		local pid = t.parent_id ~= nil and tostring(t.parent_id) or nil
		if pid ~= nil and pid ~= tostring(t.id) and byId[pid] ~= nil then
			children[pid] = children[pid] or {}
			table.insert(children[pid], t)
		else
			roots[#roots + 1] = t
		end
	end
	for _, list in pairs(children) do
		table.sort(list, function(a, b)
			local oa = tonumber(a.child_order) or 0
			local ob = tonumber(b.child_order) or 0
			if oa ~= ob then
				return oa < ob
			end
			return dates.dueSortKey(a.due) < dates.dueSortKey(b.due)
		end)
	end
	return roots, children, byId
end

local function renderTaskOrConfirm(t, depth, childCount, orphan)
	if confirmDeleteId ~= nil and tostring(t.id) == confirmDeleteId then
		return confirmRow(t)
	end
	return taskItem(t, depth, childCount, orphan)
end

local function taskList()
	local tasks = snap.tasks or {}
	local rows = {}

	-- Undo toast: shown after a complete, auto-expires after UNDO_TTL_MS.
	local ur = undoRow()
	if ur ~= nil then
		rows[#rows + 1] = ur
	end

	if #tasks == 0 then
		rows[#rows + 1] = ui.label({
			text = snap.loading and noctalia.tr("ui.panel.loading") or noctalia.tr("ui.panel.tasks.empty"),
			color = MUTED,
		})
	else
		local roots, children, byId = taskTree(tasks)
		local function append(t, depth)
			local pid = t.parent_id ~= nil and tostring(t.parent_id) or nil
			local orphan = pid ~= nil and pid ~= tostring(t.id) and byId[pid] == nil
			local kids = children[tostring(t.id)]
			if confirmDeleteId ~= nil and tostring(t.id) == confirmDeleteId then
				rows[#rows + 1] = confirmRow(t)
			elseif mode == "select" then
				rows[#rows + 1] = selectRow(t, depth)
			else
				rows[#rows + 1] = renderTaskOrConfirm(t, depth, kids ~= nil and #kids or 0, orphan)
			end
			-- Deep nesting is bounded: past three levels the indent costs more
			-- than the hierarchy tells the reader.
			if kids ~= nil and depth < MAX_INDENT_DEPTH then
				for _, c in ipairs(kids) do
					append(c, depth + 1)
				end
			end
		end
		for _, t in ipairs(roots) do
			append(t, 0)
		end
	end

	return ui.scroll({
		flexGrow = 1,
		fill = true,
		revealKey = highlightId,
	}, rows)
end

local function completedList()
	local tasks = snap.tasks or {}
	if #tasks == 0 then
		if snap.loading then
			return ui.label({ text = noctalia.tr("ui.panel.loading"), color = MUTED })
		end
		return ui.label({ text = noctalia.tr("ui.panel.tasks.completed_empty"), color = MUTED })
	end
	local rows = {}
	for _, t in ipairs(tasks) do
		-- Completed rows: circle (reopen), title + meta, open-in-Todoist only.
		-- No edit, no delete, no action expand — the task is already done.
		local p = tonumber(t.p) or 4
		local metaParts = {}
		local pname = projectName(t.project_id)
		if pname then metaParts[#metaParts + 1] = pname end
		if t.completed_at then
			-- Show date only, not full ISO timestamp.
			local d = tostring(t.completed_at):sub(1, 10)
			metaParts[#metaParts + 1] = d
		end
		local sectionItems = { ui.label({ text = t.content, maxLines = 2 }) }
		if #metaParts > 0 then
			sectionItems[#sectionItems + 1] = ui.label({
				text = table.concat(metaParts, "  ·  "),
				fontSize = 11,
				color = MUTED,
				maxLines = 1,
			})
		end
		rows[#rows + 1] = ui.row({
			gap = 6,
			align = "center",
			key = "ct" .. tostring(t.id),
			paddingV = 4,
			paddingH = 6,
			radius = 6,
		}, {
			ui.glyph({ name = "flag", size = 14, color = PCOLOR[p] or MUTED }),
			ui.button({
				key = "cchk" .. tostring(t.id),
				glyph = "circle-check",
				variant = "ghost",
				controlSize = "sm",
				tooltip = noctalia.tr("ui.panel.reopen"),
				enabled = not client.busy(),
				onClick = function()
					if client.busy() then return end
					if client.send("task.reopen", { id = tostring(t.id) }) then
						render()
					end
				end,
			}),
			ui.column({ gap = 1, flexGrow = 1 }, sectionItems),
			ui.button({
				glyph = "external-link",
				variant = "ghost",
				controlSize = "sm",
				tooltip = noctalia.tr("ui.panel.open_in_todoist"),
				onClick = function() openUrl(t.url) end,
			}),
		})
	end
	return ui.scroll({ flexGrow = 1, fill = true }, rows)
end

local function projectList()
	local projects = snap.projects or {}
	if #projects == 0 then
		return ui.label({ text = noctalia.tr("ui.panel.projects.empty"), color = MUTED })
	end
	local rows = {}
	for _, p in ipairs(projects) do
		rows[#rows + 1] = ui.button({
			text = (p.inbox and ("[Inbox]  " .. p.name) or p.name),
			variant = "ghost",
			contentAlign = "start",
			key = "p" .. tostring(p.id),
			onClick = function()
				openProject(p.id)
			end,
		})
	end
	return ui.scroll({ flexGrow = 1, fill = true }, rows)
end

-- ── edit form ───────────────────────────────────────────────────
local function findTask(id)
	if id == nil then
		return nil
	end
	id = tostring(id)
	for _, t in ipairs(snap.tasks or {}) do
		if tostring(t.id) == id then
			return t
		end
	end
	for _, v in pairs(snap.views or {}) do
		if type(v) == "table" and type(v.tasks) == "table" then
			for _, t in ipairs(v.tasks) do
				if tostring(t.id) == id then
					return t
				end
			end
		end
	end
	return nil
end

local function dueRaw(due)
	if type(due) ~= "table" then
		return ""
	end
	return due.string or due.date or ""
end

local function splitLabels(text)
	local out, seen = {}, {}
	for part in tostring(text or ""):gmatch("[^,]+") do
		local name = noctalia.string.trim(part)
		if name ~= "" and not seen[name] then
			seen[name] = true
			out[#out + 1] = name
		end
	end
	return out
end

local function sameSet(a, b)
	local function key(list)
		local t = {}
		for _, v in ipairs(list or {}) do
			t[tostring(v)] = true
		end
		return t
	end
	local ka, kb = key(a), key(b)
	for k in pairs(ka) do
		if not kb[k] then
			return false
		end
	end
	for k in pairs(kb) do
		if not ka[k] then
			return false
		end
	end
	return true
end

local function projectOptions()
	local out = {}
	for _, p in ipairs(snap.projects or {}) do
		out[#out + 1] = { id = p.id, name = p.name or "" }
	end
	table.sort(out, function(a, b)
		local ai = a.id == snap.inbox_project_id
		local bi = b.id == snap.inbox_project_id
		if ai ~= bi then
			return ai
		end
		return a.name:lower() < b.name:lower()
	end)
	return out
end

local function knownLabelNames()
	local out = {}
	for _, l in ipairs(snap.labels or {}) do
		if type(l.name) == "string" and l.name ~= "" then
			out[#out + 1] = l.name
		end
	end
	return out
end

local function priorityLabels()
	return {
		noctalia.tr("priority.p1"),
		noctalia.tr("priority.p2"),
		noctalia.tr("priority.p3"),
		noctalia.tr("priority.p4"),
	}
end

openEdit = function(t)
	if t == nil or client.busy() then
		return
	end
	editId = tostring(t.id)
	actionId, actionHover = nil, nil
	expandedDescId = nil
	editKey = editKey + 1
	editErr = nil
	edit = {
		content = t.content or "",
		description = t.description or "",
		priority = tonumber(t.p) or 4,
		due = dueRaw(t.due),
		project_id = t.project_id,
		section_id = t.section_id,
		labelsText = table.concat(t.labels or {}, ", "),
	}
	mode = "edit"
	-- Populate the label and section pickers for this project.
	client.send("meta.load", { project_id = t.project_id })
	render()
end

local function closeEdit()
	editId = nil
	edit = nil
	editErr = nil
	mode = "list"
	render()
end

-- Re-read the task from the snapshot after a mutation. Returns false when it
-- is gone (deleted elsewhere), which the caller turns into a close.
local function reseedEdit()
	local t = findTask(editId)
	if t == nil then
		return false
	end
	edit.content = t.content or ""
	edit.description = t.description or ""
	edit.priority = tonumber(t.p) or 4
	edit.due = dueRaw(t.due)
	edit.project_id = t.project_id
	edit.section_id = t.section_id
	edit.labelsText = table.concat(t.labels or {}, ", ")
	-- Re-seed the inputs, which only happens on a new key.
	editKey = editKey + 1
	return true
end

-- Only the fields that actually differ are sent. Priority crosses the client
-- (1 = highest) / API (4 = highest) boundary here.
local function editDiff()
	local t = findTask(editId)
	if t == nil or edit == nil then
		return {}, false
	end
	local c = {}
	local content = noctalia.string.trim(edit.content or "")
	if content ~= (t.content or "") and content ~= "" then
		c.content = content
	end
	local desc = edit.description or ""
	if desc ~= (t.description or "") then
		c.description = desc
	end
	local p = tonumber(edit.priority) or 4
	if p ~= (tonumber(t.p) or 4) then
		c.priority = 5 - p
	end
	local due = edit.due or ""
	if due ~= dueRaw(t.due) then
		c.due_string = (due == "") and "no date" or due
	end
	if not sameSet(splitLabels(edit.labelsText), t.labels) then
		c.labels = splitLabels(edit.labelsText)
	end
	local moved = (edit.project_id ~= t.project_id)
		or ((edit.section_id or nil) ~= (t.section_id or nil))
	return c, moved
end

local function saveEdit()
	if edit == nil or editId == nil or client.busy() then
		return
	end
	if noctalia.string.trim(edit.content or "") == "" then
		editErr = noctalia.tr("ui.panel.edit.content_required")
		render()
		return
	end
	local c, moved = editDiff()
	if next(c) == nil then
		if moved then
			-- Only the project/section changed: Save cannot do that, Move can.
			editErr = noctalia.tr("ui.panel.edit.save_use_move")
			render()
			return
		end
		closeEdit()
		return
	end
	editErr = nil
	if client.send("task.update", { id = editId, changes = c }) then
		render()
	end
end

local function moveEdit()
	if edit == nil or editId == nil or client.busy() then
		return
	end
	local _, moved = editDiff()
	if not moved then
		editErr = noctalia.tr("ui.panel.edit.move_no_change")
		render()
		return
	end
	editErr = nil
	if client.send("task.move", { id = editId, project_id = edit.project_id, section_id = edit.section_id }) then
		render()
	end
end

local function editForm()
	if edit == nil then
		return ui.label({ text = "" })
	end

	-- NOTE: the "Edit task" heading is rendered outside this scroll in render(),
	-- so it stays pinned at the top while the user scrolls through the fields.
	local items = {}

	items[#items + 1] = ui.input({
		key = "ec" .. tostring(editKey),
		value = edit.content,
		placeholder = noctalia.tr("ui.panel.edit.content"),
		onChange = function(v)
			edit.content = v or ""
		end,
	})

	items[#items + 1] = ui.label({ text = noctalia.tr("ui.panel.edit.description") })
	items[#items + 1] = ui.input({
		key = "ed" .. tostring(editKey),
		value = edit.description,
		multiline = true,
		placeholder = noctalia.tr("ui.panel.edit.description_ph"),
		onChange = function(v)
			edit.description = v or ""
		end,
	})

	local popts = priorityLabels()
	local pidx = math.max(1, math.min(4, tonumber(edit.priority) or 4))
	items[#items + 1] = ui.row({ gap = 8 }, {
		ui.column({ flexGrow = 1 }, {
			ui.label({ text = noctalia.tr("ui.panel.edit.priority") }),
			ui.select({
				options = popts,
				selectedIndex = pidx - 1,
				onChange = function(v)
					edit.priority = selIdx(v, #popts)
					render()
				end,
			}),
		}),
		ui.column({ flexGrow = 2 }, {
			ui.label({ text = noctalia.tr("ui.panel.edit.due") }),
			ui.row({ gap = 4, align = "center" }, {
				ui.input({
					key = "edu" .. tostring(editKey),
					value = edit.due,
					placeholder = noctalia.tr("ui.panel.edit.due_ph"),
					flexGrow = 1,
					onChange = function(v)
						edit.due = v or ""
					end,
				}),
				ui.button({
					glyph = "x",
					variant = "ghost",
					controlSize = "sm",
					tooltip = noctalia.tr("ui.panel.edit.clear_due"),
					onClick = function()
						edit.due = ""
						editKey = editKey + 1
						render()
					end,
				}),
			}),
		}),
	})

	local projects = projectOptions()
	local psel = 1
	for i, p in ipairs(projects) do
		if p.id == edit.project_id then
			psel = i
			break
		end
	end
	local pnames = {}
	for i, p in ipairs(projects) do
		pnames[i] = (p.id == snap.inbox_project_id) and ("[Inbox]  " .. p.name) or p.name
	end
	if #pnames == 0 then
		pnames = { noctalia.tr("ui.panel.edit.no_project") }
	end

	local secs = (edit.project_id and snap.sections and snap.sections[edit.project_id]) or {}
	local sopts = { noctalia.tr("ui.panel.edit.no_section") }
	local ssel = 1
	for i, s in ipairs(secs) do
		sopts[#sopts + 1] = s.name
		if s.id == edit.section_id then
			ssel = i + 1
		end
	end

	items[#items + 1] = ui.row({ gap = 8 }, {
		ui.column({ flexGrow = 1 }, {
			ui.label({ text = noctalia.tr("ui.panel.edit.project") }),
			ui.select({
				options = pnames,
				selectedIndex = psel - 1,
				onChange = function(v)
					local i = selIdx(v, #projects)
					local picked = projects[i]
					if picked ~= nil then
						edit.project_id = picked.id
						-- A section belongs to one project: never carry it over.
						edit.section_id = nil
						client.send("meta.load", { project_id = picked.id })
						render()
					end
				end,
			}),
		}),
		ui.column({ flexGrow = 1 }, {
			ui.label({ text = noctalia.tr("ui.panel.edit.section") }),
			ui.select({
				options = sopts,
				selectedIndex = ssel - 1,
				enabled = #secs > 0,
				onChange = function(v)
					local i = selIdx(v, #sopts)
					edit.section_id = secs[i - 1] and secs[i - 1].id or nil
					render()
				end,
			}),
		}),
	})
	if #secs == 0 then
		items[#items + 1] = ui.label({
			text = noctalia.tr("ui.panel.edit.no_sections"),
			fontSize = 11,
			color = MUTED,
			maxLines = 1,
		})
	end

	items[#items + 1] = ui.label({ text = noctalia.tr("ui.panel.edit.labels") })
	items[#items + 1] = ui.input({
		key = "el" .. tostring(editKey),
		value = edit.labelsText,
		placeholder = noctalia.tr("ui.panel.edit.labels_ph"),
		onChange = function(v)
			edit.labelsText = v or ""
		end,
	})
	local known = knownLabelNames()
	if #known > 0 then
		items[#items + 1] = ui.label({
			text = noctalia.tr("ui.panel.edit.labels_known", { labels = table.concat(known, ", ") }),
			fontSize = 11,
			color = MUTED,
			maxLines = 2,
		})
	end

	if editErr then
		items[#items + 1] = ui.label({ text = editErr, color = DANGER, maxLines = 2 })
	end

	items[#items + 1] = ui.row({ gap = 6, align = "center" }, {
		ui.button({
			text = noctalia.tr("ui.panel.edit.save"),
			variant = "primary",
			controlSize = "sm",
			-- Text inputs are uncontrolled and do not re-render on every keystroke,
			-- so a diff-driven `enabled` would stay false while typing. Gate on the
			-- in-flight command only; the handlers no-op when nothing changed.
			enabled = not client.busy(),
			onClick = saveEdit,
		}),
		ui.button({
			text = noctalia.tr("ui.panel.edit.move"),
			variant = "secondary",
			controlSize = "sm",
			enabled = not client.busy(),
			onClick = moveEdit,
		}),
		ui.button({
			text = noctalia.tr("ui.panel.edit.cancel"),
			variant = "ghost",
			controlSize = "sm",
			enabled = not client.busy(),
			onClick = closeEdit,
		}),
	})

	return ui.scroll({ flexGrow = 1, fill = true }, {
		ui.column({ gap = 8 }, items),
	})
end

local function onboardingCard()
	return uiOnboarding.card({
		openUrl = openUrl,
	})
end

local function helpView()
	return uiHelp.view()
end

local function searchView()
	local query = searchQuery()
	local list, haveRemote = searchResults(query)

	local inputRow = ui.row({ gap = 6, align = "center" }, {
		ui.input({
			key = "search" .. tostring(searchKey),
			value = "",
			placeholder = noctalia.tr("ui.panel.search.placeholder"),
			flexGrow = 1,
			controlSize = "md",
			focus = true,
			onChange = function(text)
				searchText = text or ""
				searchPendingAt = noctalia.nowMs()
				-- Same key, so the input keeps its buffer, caret, and focus.
				render()
			end,
			onSubmit = sendSearch,
		}),
		ui.button({
			glyph = "x",
			variant = "ghost",
			controlSize = "md",
			tooltip = noctalia.tr("ui.panel.search.clear"),
			onClick = exitSearch,
		}),
	})

	local meta
	if query == "" then
		meta = noctalia.tr("ui.panel.search.hint")
	elseif #list == 0 then
		meta = noctalia.tr("ui.panel.search.empty")
	else
		meta = noctalia.tr("ui.panel.search.results", {
			count = #list,
			source = noctalia.tr(haveRemote and "ui.panel.search.server" or "ui.panel.search.local"),
		})
	end

	local rows = {}
	for _, t in ipairs(list) do
		rows[#rows + 1] = renderTaskOrConfirm(t)
	end

	return ui.column({ gap = 8, flexGrow = 1 }, {
		inputRow,
		ui.label({ text = meta, fontSize = 11, color = MUTED, maxLines = 2 }),
		ui.scroll({ flexGrow = 1, fill = true }, rows),
	})
end

local function body()
	if mode == "help" then
		return helpView()
	end
	if snap.token_configured == false then
		return onboardingCard()
	end
	if mode == "edit" then
		return editForm()
	end
	if mode == "projects" then
		return projectList()
	end
	if mode == "search" then
		return searchView()
	end
	if mode == "list" and view() == "completed" then
		return completedList()
	end
	return taskList()
end

local function selectBar()
	local n = selectedCount
	return ui.column({ key = "select-bar", gap = 6 }, {
		ui.separator({}),
		ui.row({ gap = 6, align = "center" }, {
			ui.label({
				text = noctalia.tr("ui.panel.select.count", { count = n }),
				flexGrow = 1,
				fontSize = 12,
				color = n > 0 and nil or MUTED,
				maxLines = 1,
			}),
			ui.button({
				text = noctalia.tr("ui.panel.complete"),
				variant = "primary",
				controlSize = "sm",
				enabled = n > 0 and not client.busy(),
				onClick = completeSelected,
			}),
			ui.button({
				text = noctalia.tr("ui.panel.select.clear"),
				variant = "ghost",
				controlSize = "sm",
				enabled = n > 0 and not client.busy(),
				onClick = function()
					clearSelection()
					render()
				end,
			}),
			ui.button({
				text = noctalia.tr("ui.panel.select.exit"),
				variant = "ghost",
				controlSize = "sm",
				onClick = exitSelect,
			}),
		}),
	})
end

local function clockOf(ms)
	if type(ms) ~= "number" then
		return nil
	end
	local ok, text = pcall(os.date, "%H:%M", math.floor(ms / 1000))
	return ok and text or nil
end

local function footer()
	-- Resolve the status/error banner (shared by all modes).
	local banner = nil
	local network = snap.network
	if network ~= nil and network.online == false and network.mode ~= "off" then
		local at = clockOf(network.last_ok_at or snap.fetched_at)
		local text = at and noctalia.tr("ui.panel.offline.banner", { time = at })
			or noctalia.tr("ui.panel.offline.banner_nodata")
		banner = ui.row({ key = "offline-banner", gap = 6, align = "center" }, {
			ui.label({ text = text, color = "#f5a524", flexGrow = 1, maxLines = 2 }),
			ui.button({
				key = "offline-retry",
				text = noctalia.tr("ui.panel.offline.retry"),
				variant = "ghost",
				controlSize = "sm",
				onClick = function()
					if client.send("ping", {}) then
						render()
					end
				end,
			}),
		})
	elseif snap.outbox_error then
		banner = ui.label({
			text = noctalia.tr("ui.panel.offline.sync_failed", { kind = errText(snap.outbox_error.err) }),
			color = DANGER,
			maxLines = 2,
		})
	elseif snap.error then
		banner = ui.label({
			text = errText(snap.error),
			color = (snap.error.kind == "auth") and DANGER or MUTED,
			maxLines = 2,
		})
	elseif statusText then
		banner = ui.label({
			text = statusText,
			color = (statusKind == "err" and DANGER) or (statusKind == "warn" and "#f5a524") or MUTED,
			maxLines = 2,
		})
	end

	-- In edit mode or help mode there is no quick-add and no separator: the scroll
	-- needs every pixel. Only the banner (if any) is shown.
	if mode == "edit" or mode == "help" then
		if banner then
			return banner
		end
		return nil
	end

	-- Pinned quick-add lives in the footer so it is always visible and never
	-- pushed away by a long list of tasks.
	local items = {}
	if mode == "select" then
		items[#items + 1] = selectBar()
	elseif snap.token_configured ~= false and mode == "list" and view() ~= "completed" then
		items[#items + 1] = composer.render()
	end

	if banner then
		if #items == 0 then
			items[#items + 1] = ui.separator({})
		end
		items[#items + 1] = banner
	end

	if #items == 0 then
		return nil
	end
	return ui.column({ gap = 8 }, items)
end

defaultsSummary = function()
	local d = snap.defaults or {}
	local parts = {}
	if type(d.project) == "string" and noctalia.string.trim(d.project) ~= "" then
		parts[#parts + 1] = "#" .. noctalia.string.trim(d.project)
	end
	if type(d.labels) == "table" then
		for _, l in ipairs(d.labels) do
			if type(l) == "string" and noctalia.string.trim(l) ~= "" then
				parts[#parts + 1] = "@" .. noctalia.string.trim(l)
			end
		end
	end
	if type(d.priority) == "string" and d.priority ~= "" and d.priority ~= "none" then
		parts[#parts + 1] = d.priority
	end
	if #parts == 0 then
		return nil
	end
	return table.concat(parts, " ")
end

render = function()
	local items = { header() }
	if mode == "help" then
		items[#items + 1] = ui.row({ align = "center", gap = 8 }, {
			ui.button({
				glyph = "arrow-left",
				variant = "ghost",
				controlSize = "sm",
				onClick = function()
					mode = "list"
					render()
				end,
			}),
			ui.label({
				text = noctalia.tr("ui.panel.help_view.title"),
				fontSize = 14,
				fontWeight = "bold",
				maxLines = 1,
			}),
		})
	elseif snap.token_configured == false then
		-- Onboarding takes the full body below the header
	elseif mode == "edit" then
		-- Pin the heading above the scroll so it stays visible while the user
		-- scrolls through all the edit fields.
		items[#items + 1] = ui.label({
			text = noctalia.tr("ui.panel.edit.heading"),
			fontSize = 14,
			fontWeight = "bold",
			maxLines = 1,
		})
	else
		items[#items + 1] = tiles()
		items[#items + 1] = nav()
	end
	items[#items + 1] = body()
	local f = footer()
	if f ~= nil then
		items[#items + 1] = f
	end
	panel.render(ui.column({ gap = 10, padding = 12, flexGrow = 1 }, items))
end

-- ── protocol ────────────────────────────────────────────────────
noctalia.state.watch("todoist", function(msg)
	if type(msg) ~= "table" then
		return
	end
	snap = msg
	if open then
		render()
	end
end)

noctalia.state.watch("svc_boot", function()
	-- The service restarted: any in-flight command died with its old VM.
	if client.busy() then
		client.abandon()
		setStatus("warn", noctalia.tr("err.timeout"))
	end
end)

noctalia.state.watch("evt.panel", function(msg)
	local op = client.take(msg)
	if op == nil then
		return
	end
	if op == "ping" then
		if msg.ok then
			setStatus("ok", noctalia.tr("ui.panel.status.ok"))
		else
			setStatus("err", errText(msg.err))
		end
	elseif op == "task.create" then
		if msg.ok then
			snap.error = nil
			snap.outbox_error = nil
			if type(msg.data) == "table" and msg.data.queued then
				setStatus("warn", noctalia.tr("ui.panel.offline.queued"))
			else
				setStatus("ok", noctalia.tr("ui.panel.quick.sent"))
			end
			noctalia.notify(noctalia.tr("notify.created"))
		elseif msg.unknown_outcome then
			setStatus("warn", noctalia.tr("err.unknown_outcome"))
			noctalia.notifyError(noctalia.tr("notify.unknown"), noctalia.tr("err.unknown_outcome"))
		else
			setStatus("err", errText(msg.err))
			noctalia.notifyError(noctalia.tr("notify.failed"), errText(msg.err))
		end
		render()
	elseif op == "task.complete" or op == "task.reopen" or op == "task.delete" then
		if msg.ok then
			snap.error = nil
			if type(msg.data) == "table" and msg.data.queued then
				-- Nothing to undo: the close has not reached Todoist yet.
				undo = nil
				setStatus("warn", noctalia.tr("ui.panel.offline.queued"))
			else
				statusKind, statusText = nil, nil
			end
		elseif msg.unknown_outcome then
			-- The mutation may or may not have landed: re-read rather than
			-- retry, so we never close or reopen a task twice.
			setStatus("warn", noctalia.tr("err.unknown_outcome_refresh"))
			-- Undo is no longer safe: we don't know whether the action landed.
			undo = nil
			client.send("tasks.refresh", {})
		else
			setStatus("err", errText(msg.err))
			-- Complete failed: the task was never removed, so undo is moot.
			undo = nil
		end
		render()
	elseif op == "tasks.complete_many" then
		if msg.ok then
			local completed = (type(msg.data) == "table" and msg.data.completed) or {}
			if #completed > 0 then
				undo = { ids = completed, expiry = noctalia.nowMs() + UNDO_TTL_MS }
			end
			snap.error = nil
			statusKind, statusText = nil, nil
			clearSelection()
			mode = "list"
			render()
		elseif msg.unknown_outcome then
			setStatus("warn", noctalia.tr("err.unknown_outcome_refresh"))
			undo = nil
			clearSelection()
			mode = "list"
			client.send("tasks.refresh", {})
			render()
		else
			local doneIds = (type(msg.data) == "table" and msg.data.completed) or {}
			local failed = (type(msg.data) == "table" and msg.data.failed) or {}
			if #doneIds > 0 then
				undo = { ids = doneIds, expiry = noctalia.nowMs() + UNDO_TTL_MS }
			end
			if #failed > 0 then
				-- Keep the failures selected so a retry is one click away.
				selected = {}
				for _, f in ipairs(failed) do
					if f.id ~= nil then
						selected[tostring(f.id)] = true
					end
				end
				selectedCount = #failed
				setStatus("err", noctalia.tr("ui.panel.select.partial", { done = #doneIds, failed = #failed }))
			else
				setStatus("err", errText(msg.err))
				clearSelection()
			end
			render()
		end
	elseif op == "tasks.reopen_many" then
		if msg.ok then
			snap.error = nil
			statusKind, statusText = nil, nil
		else
			setStatus("err", errText(msg.err))
		end
		render()
	elseif op == "task.update" or op == "task.move" then
		if msg.ok then
			snap.error = nil
			statusKind, statusText = nil, nil
			if editId ~= nil then
				-- The service already replaced the row from the server object;
				-- re-read it so the form shows the truth and its buttons agree.
				if reseedEdit() then
					local changes, moved = editDiff()
					if next(changes) == nil and not moved then
						closeEdit()
					else
						render()
					end
				else
					closeEdit()
				end
			else
				render()
			end
		elseif msg.unknown_outcome then
			setStatus("warn", noctalia.tr("err.unknown_outcome_refresh"))
			client.send("tasks.refresh", {})
		else
			editErr = errText(msg.err)
			setStatus("err", editErr)
		end
		render()
	elseif op == "project.create" or op == "section.create" or op == "label.create" then
		local kind = op:match("^(%a+)%.create$")
		if msg.ok then
			snap.error = nil
			statusKind, statusText = nil, nil
			composer.onCreated(kind, msg.data)
		elseif msg.unknown_outcome then
			setStatus("warn", noctalia.tr("err.unknown_outcome"))
			render()
		else
			setStatus("err", errText(msg.err))
			render()
		end
	elseif op == "meta.load" then
		if not msg.ok then
			setStatus("warn", errText(msg.err))
		end
		render()
	elseif op == "tasks.search" then
		if not msg.ok then
			setStatus("err", errText(msg.err))
		else
			render()
		end
	elseif op == "tasks.fetch" or op == "tasks.refresh" then
		if msg.ok then
			snap.error = nil
			if statusKind ~= "ok" then
				statusText = nil
			end
		else
			setStatus("err", errText(msg.err))
		end
		render()
	end
end)

-- ── lifecycle ───────────────────────────────────────────────────
function onOpen(_context)
	open = true
	local current = noctalia.state.get("todoist")
	if type(current) == "table" then
		snap = current
	end

	-- Restore previous session state so the user can continue where they left off (Issue #2)
	local session = noctalia.state.get("panel_session")
	if type(session) == "table" then
		if session.mode and session.mode ~= "edit" and session.mode ~= "help" then
			mode = session.mode
		end
		if type(session.quickText) == "string" and session.quickText ~= "" then
			composer.setText(session.quickText)
		end
		if type(session.quickDesc) == "string" and session.quickDesc ~= "" then
			composer.setDescription(session.quickDesc)
		end
		if session.showQuickDesc ~= nil then
			composer.setShowDescription(session.showQuickDesc)
		end
	end

	-- Deep link from the launcher: switch to the task's project and reveal it.
	local focus = noctalia.state.get("open_task")
	if type(focus) == "table" and focus.id ~= nil then
		noctalia.state.set("open_task", nil)
		highlightId = tostring(focus.id)
		if type(focus.project_id) == "string" and focus.project_id ~= "" then
			mode = "list"
			client.send("tasks.fetch", { view = "project", project_id = focus.project_id })
		end
	end

	render()
end

function onClose()
	open = false
	client.abandon()
	if mode == "search" then
		mode = "list"
		searchText = ""
		searchSent = nil
		searchPendingAt = nil
		noctalia.setUpdateInterval(1000)
	end
	highlightId = nil
	actionId, actionHover = nil, nil
	expandedDescId = nil
	subtaskParentId = nil
	undo = nil
	clearSelection()

	-- Maintain session state across dismissals (Issue #2)
	noctalia.state.set("panel_session", {
		mode = (mode ~= "help") and mode or "list",
		view = snap.view,
		quickText = composer.text(),
		quickDesc = composer.description(),
		showQuickDesc = composer.showDescription(),
	})
end

function update()
	if not open then
		return
	end
	if client.watchdog() then
		setStatus("warn", noctalia.tr("err.timeout"))
		render()
	end
	-- Auto-expire the undo toast when the window has passed.
	if undo ~= nil and noctalia.nowMs() > undo.expiry then
		clearUndo()
	end

	-- Debounced server search: one request per pause in typing, never while a
	-- command is already in flight.
	if mode == "search" then
		local query = searchQuery()
		if query == "" then
			searchSent = nil
			searchPendingAt = nil
		elseif searchPendingAt ~= nil and query ~= searchSent
			and (noctalia.nowMs() - searchPendingAt) >= SEARCH_DEBOUNCE_MS then
			sendSearch()
		end
	end
end
