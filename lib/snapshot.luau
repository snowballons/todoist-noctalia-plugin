--!nonstrict
-- lib/snapshot.luau
-- Shared read-only helpers for inspecting the published Todoist snapshot and
-- formatting error messages across panel, launcher, and service.
local M = {}

function M.projectName(snap, id)
	if type(snap) ~= "table" or id == nil then
		return nil
	end
	for _, p in ipairs(snap.projects or {}) do
		if p.id == id then
			return p.name
		end
	end
	return nil
end

-- Every task the service has cached, de-duplicated across views (excluding
-- any non-view entries such as search).
function M.candidates(snap)
	local seen, out = {}, {}
	if type(snap) ~= "table" then
		return out
	end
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

function M.errText(err)
	local kind = (type(err) == "table" and err.kind) or "server"
	local key = "err." .. tostring(kind)
	local s = noctalia.tr(key)
	-- noctalia.tr falls back to the key itself when unknown
	if s == key then
		return noctalia.tr("err.server")
	end
	return s
end

return M
