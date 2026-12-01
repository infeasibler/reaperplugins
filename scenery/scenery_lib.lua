-- @noindex
-- Scenery - shared library
-- Loaded by the Scenery action scripts via dofile(). Not an action itself.

local M = {}

M.EXT_SECTION = "Scenery"
M.SCENE_PREFIX = "Scene"
M.DEFAULT_BARS = 8
M.DEFAULT_COLOR_RGB = { 0x30, 0x80, 0xC0 }

-- ---------------------------------------------------------------- config

local function ext_get(key, fallback)
    local v = reaper.GetExtState(M.EXT_SECTION, key)
    if v == nil or v == "" then return fallback end
    return v
end

function M.get_config()
    local rgb = ext_get("region_color", table.concat(M.DEFAULT_COLOR_RGB, ","))
    local r, g, b = rgb:match("^(%d+),(%d+),(%d+)$")
    if not r then r, g, b = M.DEFAULT_COLOR_RGB[1], M.DEFAULT_COLOR_RGB[2], M.DEFAULT_COLOR_RGB[3] end
    return {
        default_bars        = math.max(1, math.floor(tonumber(ext_get("default_bars", M.DEFAULT_BARS)) or M.DEFAULT_BARS)),
        color_r             = tonumber(r), color_g = tonumber(g), color_b = tonumber(b),
        follow_enabled      = ext_get("follow_enabled", "1") == "1",
        record_auto_loop    = ext_get("record_auto_loop", "1") == "1",
        record_backfill     = ext_get("record_backfill", "0") == "1",
        record_lead_in      = ext_get("record_lead_in", "0") == "1",
        record_lead_out     = ext_get("record_lead_out", "0") == "1",
        record_lead_out_bars = math.max(0, tonumber(ext_get("record_lead_out_bars", "0.5")) or 0.5),
        record_end_of_bar   = ext_get("record_end_of_bar", "1") == "1",
        wait_for_scene_end  = ext_get("wait_for_scene_end", "0") == "1",
        switch_wait_bars    = math.max(0, math.floor(tonumber(ext_get("switch_wait_bars", "1")) or 1)),
        skip_occupied_tracks = ext_get("skip_occupied_tracks", "0") == "1",
        skip_track_guids    = ext_get("skip_track_guids", ""),
        auto_repeat         = ext_get("auto_repeat", "1") == "1",
        insert_after_current = ext_get("insert_after_current", "0") == "1",
        copy_automation     = ext_get("copy_automation", "1") == "1",
        confirm_destructive = ext_get("confirm_destructive", "1") == "1",
        poll_interval       = tonumber(ext_get("poll_interval", "0.008")) or 0.008,
    }
end

function M.set_config(key, value)
    reaper.SetExtState(M.EXT_SECTION, key, tostring(value), true)
end

function M.region_color(cfg)
    return reaper.ColorToNative(cfg.color_r, cfg.color_g, cfg.color_b) | 0x1000000
end

function M.get_smooth_seek()
    local ok, value = reaper.get_config_var_string("smoothseek")
    return ok and value ~= "0"
end

function M.set_smooth_seek(enabled)
    reaper.set_config_var_string("smoothseek", enabled and "1" or "0", 1)
end

-- ------------------------------------------------------------- bar maths

-- Measure index (0-based) containing the given time, per the project tempo map.
function M.measure_at(time)
    local _, measures = reaper.TimeMap2_timeToBeats(0, time)
    return measures
end

function M.measure_start_time(measure)
    return reaper.TimeMap2_beatsToTime(0, 0.0, measure)
end

-- Start of the bar containing `time`; mode "next" rounds up unless already on a
-- bar (within `tolerance`, so a small overshoot past a boundary snaps back to it
-- instead of rounding all the way up to the next bar).
function M.snap_to_bar(time, mode, tolerance)
    tolerance = tolerance or 1e-9
    local measure = M.measure_at(time)
    local at = M.measure_start_time(measure)
    if mode == "next" and (time - at) > tolerance then
        return M.measure_start_time(measure + 1)
    end
    return at
end

-- End time of a run of `bars` bars starting at `start_time`, honouring tempo/time-sig changes.
function M.bars_to_time(start_time, bars)
    return M.measure_start_time(M.measure_at(start_time) + bars)
end

function M.bars_between(start_time, end_time)
    return M.measure_at(end_time) - M.measure_at(start_time)
end

local function next_phrase_end_measure(current_measure, bars)
    bars = math.max(1, math.floor(tonumber(bars) or 1))
    return (math.floor(current_measure / bars) + 1) * bars
end

local function measure_offset_time(measure, bars)
    bars = math.max(0, tonumber(bars) or 0)
    local whole_bars = math.floor(bars)
    local fraction = bars - whole_bars
    local start_time = M.measure_start_time(measure + whole_bars)
    if fraction <= 1e-9 then return start_time end
    local end_time = M.measure_start_time(measure + whole_bars + 1)
    local start_qn = reaper.TimeMap2_timeToQN(0, start_time)
    local end_qn = reaper.TimeMap2_timeToQN(0, end_time)
    return reaper.TimeMap2_QNToTime(0, start_qn + (end_qn - start_qn) * fraction)
end

local function offset_time_by_bars(time, bars)
    local measure = M.measure_at(time)
    local measure_start = M.measure_start_time(measure)
    local measure_end = M.measure_start_time(measure + 1)
    local start_qn = reaper.TimeMap2_timeToQN(0, measure_start)
    local end_qn = reaper.TimeMap2_timeToQN(0, measure_end)
    local position_qn = reaper.TimeMap2_timeToQN(0, time)
    local measure_position = measure + (position_qn - start_qn) / (end_qn - start_qn)
    local target_position = measure_position - math.max(0, tonumber(bars) or 0)
    local target_measure = math.floor(target_position)
    local target_fraction = target_position - target_measure
    local target_start = M.measure_start_time(target_measure)
    local target_end = M.measure_start_time(target_measure + 1)
    local target_start_qn = reaper.TimeMap2_timeToQN(0, target_start)
    local target_end_qn = reaper.TimeMap2_timeToQN(0, target_end)
    return reaper.TimeMap2_QNToTime(0,
        target_start_qn + (target_end_qn - target_start_qn) * target_fraction)
end

-- ----------------------------------------------------------- scene model

-- Every region is treated as a scene, whatever it's named - the user can
-- create/rename regions directly in REAPER's timeline/Region Manager and
-- Scenery will pick them up. `num` is the positional (timeline) number,
-- computed fresh each scan rather than stored in the name. A trailing " >>"
-- in the region name marks the scene as linked to its immediate successor
-- (see M.link_chain); it's stripped out of `label` so rename dialogs and the
-- launcher's list never show it.
function M.scan_scenes()
    local scenes = {}
    local i = 0
    while true do
        local retval, isrgn, pos, rgnend, name, markrgnindex, color = reaper.EnumProjectMarkers3(0, i)
        if retval == 0 then break end
        if isrgn then
            local linked = name:match(">>%s*$") ~= nil
            local label = linked and name:gsub("%s*>>%s*$", "") or name
            scenes[#scenes + 1] = {
                enum_idx = i, pos = pos, rgnend = rgnend,
                name = name, label = label, linked = linked, id = markrgnindex, color = color,
            }
        end
        i = i + 1
    end
    -- table.sort's tie-break for equal keys isn't stable/deterministic, so two
    -- regions starting at the same point (a nested scene and the first scene
    -- it contains) could swap order from one scan to the next. Breaking ties
    -- by longest-first keeps the containing (nested) region ordered before
    -- the shorter one it wraps, so scene_at's first-match always resolves to
    -- the nested scene rather than randomly flipping to the inner one.
    table.sort(scenes, function(a, b)
        if a.pos ~= b.pos then return a.pos < b.pos end
        return a.rgnend > b.rgnend
    end)
    for n, s in ipairs(scenes) do s.num = n end
    return scenes
end

-- Builds a region name from a (user-chosen, possibly empty) label plus the
-- link-chain suffix. Unlike scene numbers, labels are never rewritten by
-- Scenery on its own - only explicit renames or link toggles touch them.
function M.scene_name(label, linked)
    local base = label or ""
    return linked and (base .. " >>") or base
end

local function write_scene(s, name)
    reaper.SetProjectMarkerByIndex2(0, s.enum_idx, true, s.pos, s.rgnend, s.id, name, s.color, 0)
end

function M.rename_scene(scene, label)
    write_scene(scene, M.scene_name(label, scene.linked))
end

-- Only the last scene can be resized; earlier ones would overlap their neighbour.
function M.set_scene_length(scene, bars)
    local stop = M.bars_to_time(scene.pos, bars)
    reaper.SetProjectMarkerByIndex2(0, scene.enum_idx, true, scene.pos, stop, scene.id,
        M.scene_name(scene.label, scene.linked), scene.color, 0)
    return stop
end

-- ------------------------------------------------------------ link chains

function M.is_linked_to_next(scene)
    return scene.linked == true
end

function M.set_linked_to_next(scene, linked)
    write_scene(scene, M.scene_name(scene.label, linked))
end

-- The full ordered chain of consecutive linked scenes containing `scene`,
-- regardless of whether it's the head, middle, or tail of that chain.
function M.link_chain(scene, scenes)
    scenes = scenes or M.scan_scenes()
    local head = scene
    while true do
        local prev = scenes[head.num - 1]
        if prev and prev.linked then head = prev else break end
    end
    local chain = { head }
    local current = head
    while current.linked do
        local nxt = scenes[current.num + 1]
        if not nxt then break end
        chain[#chain + 1] = nxt
        current = nxt
    end
    return chain
end

function M.active_link_chain(scenes)
    scenes = scenes or M.scan_scenes()
    local scene = M.active_scene(scenes)
    if not scene then return nil end
    return M.link_chain(scene, scenes)
end

-- The loop range spanning `scene`'s whole link chain (just itself if unlinked).
function M.chain_bounds(scene, scenes)
    local chain = M.link_chain(scene, scenes)
    return chain[1].pos, chain[#chain].rgnend, chain
end

function M.scene_move_plan(scene, before_scene, scenes)
    local start_time, end_time, chain = M.chain_bounds(scene, scenes)
    local destination = scenes[#scenes].rgnend
    if before_scene then
        destination = M.link_chain(before_scene, scenes)[1].pos
    end
    if destination >= start_time and destination <= end_time then return nil end
    local duration = end_time - start_time
    if duration <= 0 then return nil end
    local ranges
    if destination < start_time then
        ranges = {
            { start_time = destination, end_time = start_time, offset = duration },
            { start_time = start_time, end_time = end_time, offset = destination - start_time },
        }
    else
        ranges = {
            { start_time = start_time, end_time = end_time, offset = destination - end_time },
            { start_time = end_time, end_time = destination, offset = -duration },
        }
    end
    return { ranges = ranges, chain = chain }
end

local function move_offset(plan, time)
    for _, range in ipairs(plan.ranges) do
        if time >= range.start_time - 1e-9 and time < range.end_time - 1e-9 then
            return range.offset
        end
    end
    return 0
end

local function move_cuts(plan)
    return { plan.ranges[1].start_time, plan.ranges[1].end_time, plan.ranges[2].end_time }
end

local function move_item_parts(item, cuts, tolerance)
    local parts = { item }
    local current = item
    for _, cut in ipairs(cuts) do
        local position = reaper.GetMediaItemInfo_Value(current, "D_POSITION")
        local finish = position + reaper.GetMediaItemInfo_Value(current, "D_LENGTH")
        if cut - position >= tolerance and finish - cut >= tolerance then
            current = reaper.SplitMediaItem(current, cut)
            if not current then error("REAPER refused an item split at " .. cut .. " s.", 0) end
            parts[#parts + 1] = current
        end
    end
    return parts
end

local automation_properties = {
    "D_POOL_ID", "D_POSITION", "D_LENGTH", "D_STARTOFFS", "D_PLAYRATE",
    "D_BASELINE", "D_AMPLITUDE", "D_LOOPSRC", "D_UISEL", "D_MUTE",
}

local function automation_snapshot(envelope)
    local items = {}
    for index = 0, reaper.CountAutomationItems(envelope) - 1 do
        local item = {}
        for _, property in ipairs(automation_properties) do
            item[property] = reaper.GetSetAutomationItemInfo(envelope, index, property, 0, false)
        end
        items[#items + 1] = item
    end
    return items
end

local function find_automation_item(envelope, item)
    for index = 0, reaper.CountAutomationItems(envelope) - 1 do
        local matches = true
        for _, property in ipairs({ "D_POOL_ID", "D_POSITION", "D_LENGTH", "D_STARTOFFS" }) do
            local value = reaper.GetSetAutomationItemInfo(envelope, index, property, 0, false)
            if math.abs(value - item[property]) > 1e-9 then matches = false; break end
        end
        if matches then return index end
    end
    error("An automation item changed during the move.", 0)
end

local function move_automation_items(envelope, items, plan, cuts)
    local staged = {}
    local staging_time = reaper.GetProjectLength(0) + 1
    for _, item in ipairs(items) do
        local start_time = item.D_POSITION
        local finish = start_time + item.D_LENGTH
        if finish > cuts[1] and start_time < cuts[#cuts] then
            local index = find_automation_item(envelope, item)
            reaper.GetSetAutomationItemInfo(envelope, index, "D_POSITION", staging_time, true)
            item.original_position = start_time
            item.D_POSITION = staging_time
            staged[#staged + 1] = item
            staging_time = staging_time + item.D_LENGTH + 1
        end
    end
    for _, item in ipairs(staged) do
        local edges = { item.original_position }
        for _, cut in ipairs(cuts) do
            if cut > item.original_position + 1e-9
                and cut < item.original_position + item.D_LENGTH - 1e-9 then
                edges[#edges + 1] = cut
            end
        end
        edges[#edges + 1] = item.original_position + item.D_LENGTH
        for part_index = 1, #edges - 1 do
            local start_time = edges[part_index]
            local length = edges[part_index + 1] - start_time
            local position = start_time + move_offset(plan, start_time)
            local index
            if part_index == 1 then
                index = find_automation_item(envelope, item)
            else
                index = reaper.InsertAutomationItem(envelope, item.D_POOL_ID, position, length)
                if index < 0 then error("REAPER refused an automation item split.", 0) end
            end
            for _, property in ipairs({ "D_PLAYRATE", "D_BASELINE", "D_AMPLITUDE", "D_LOOPSRC", "D_UISEL", "D_MUTE" }) do
                reaper.GetSetAutomationItemInfo(envelope, index, property, item[property], true)
            end
            reaper.GetSetAutomationItemInfo(envelope, index, "D_STARTOFFS",
                item.D_STARTOFFS + (start_time - item.original_position) * item.D_PLAYRATE, true)
            reaper.GetSetAutomationItemInfo(envelope, index, "D_LENGTH", length, true)
            reaper.GetSetAutomationItemInfo(envelope, index, "D_POSITION", position, true)
        end
    end
end

local function move_envelope(envelope, plan, cuts, sample_rate)
    local points = {}
    for index = 0, reaper.CountEnvelopePointsEx(envelope, -1) - 1 do
        local ok, time, value, shape, tension, selected = reaper.GetEnvelopePointEx(envelope, -1, index)
        if not ok then error("Could not read a track automation point.", 0) end
        points[#points + 1] = { time = time, value = value, shape = shape, tension = tension, selected = selected }
    end
    local items = automation_snapshot(envelope)
    if #points > 0 then
        for index, item in ipairs(items) do
            reaper.GetSetAutomationItemInfo(envelope, index - 1, "D_MUTE", 1, true)
        end
        local guards = {}
        for _, cut in ipairs(cuts) do
            for _, time in ipairs({ math.max(0, cut - 1 / sample_rate), cut }) do
                local _, value = reaper.Envelope_Evaluate(envelope, time, sample_rate, 1)
                local point_index = reaper.GetEnvelopePointByTimeEx(envelope, -1, time)
                local _, _, _, shape, tension = reaper.GetEnvelopePointEx(envelope, -1, math.max(0, point_index))
                guards[#guards + 1] = { time = time, value = value, shape = shape or 0, tension = tension or 0 }
            end
        end
        for index, item in ipairs(items) do
            reaper.GetSetAutomationItemInfo(envelope, index - 1, "D_MUTE", item.D_MUTE, true)
        end
        for _, guard in ipairs(guards) do
            local exists = false
            for _, point in ipairs(points) do
                if math.abs(point.time - guard.time) < 1e-9 then exists = true; break end
            end
            if not exists then points[#points + 1] = guard end
        end
        for index = reaper.CountEnvelopePointsEx(envelope, -1) - 1, 0, -1 do
            if not reaper.DeleteEnvelopePointEx(envelope, -1, index) then
                error("Could not update track automation.", 0)
            end
        end
        for _, point in ipairs(points) do
            local time = point.time + move_offset(plan, point.time)
            if not reaper.InsertEnvelopePointEx(envelope, -1, time, point.value,
                point.shape, point.tension, point.selected or false, true) then
                error("Could not move a track automation point.", 0)
            end
        end
        reaper.Envelope_SortPointsEx(envelope, -1)
    end
    move_automation_items(envelope, items, plan, cuts)
end

function M.move_scene(scene, before_scene, scenes)
    if reaper.GetPlayState() ~= 0 then return false, "Stop playback before reordering scenes." end
    scenes = scenes or M.scan_scenes()
    local plan = M.scene_move_plan(scene, before_scene, scenes)
    if not plan then return true end
    local cuts = move_cuts(plan)
    for _, candidate in ipairs(scenes) do
        for _, cut in ipairs(cuts) do
            if candidate.pos < cut - 1e-9 and candidate.rgnend > cut + 1e-9 then
                return false, "A region crosses a move boundary. Separate overlapping regions before reordering."
            end
        end
    end
    local sample_rate = reaper.GetSetProjectInfo(0, "PROJECT_SRATE", 0, false)
    if sample_rate <= 0 then sample_rate = 48000 end
    local markers = {}
    local marker_index = 0
    while true do
        local retval, is_region, position, finish, name, id, color = reaper.EnumProjectMarkers3(0, marker_index)
        if retval == 0 then break end
        markers[#markers + 1] = { index = marker_index, is_region = is_region, position = position,
            finish = finish, name = name, id = id, color = color }
        marker_index = marker_index + 1
    end
    local tracks = {}
    for index = 0, reaper.CountTracks(0) - 1 do tracks[#tracks + 1] = reaper.GetTrack(0, index) end
    tracks[#tracks + 1] = reaper.GetMasterTrack(0)
    local snapshots = {}
    for _, track in ipairs(tracks) do
        local ok, chunk = reaper.GetTrackStateChunk(track, "", false)
        if not ok then return false, "Could not save track state before the move." end
        snapshots[#snapshots + 1] = { track = track, chunk = chunk }
        for index = 0, reaper.CountTrackMediaItems(track) - 1 do
            local item = reaper.GetTrackMediaItem(track, index)
            local position = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
            local finish = position + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
            if finish > cuts[1] and position < cuts[#cuts]
                and (reaper.GetMediaItemInfo_Value(item, "C_LOCK") & 1) ~= 0 then
                return false, "An item in the affected time range is locked."
            end
        end
    end
    local ok, message = pcall(function()
        for _, track in ipairs(tracks) do
            local items = {}
            for index = 0, reaper.CountTrackMediaItems(track) - 1 do
                items[#items + 1] = reaper.GetTrackMediaItem(track, index)
            end
            for _, item in ipairs(items) do
                for _, part in ipairs(move_item_parts(item, cuts, 1 / sample_rate)) do
                    local position = reaper.GetMediaItemInfo_Value(part, "D_POSITION")
                    local normalized = position
                    for _, cut in ipairs(cuts) do
                        if math.abs(position - cut) < 1 / sample_rate then normalized = cut; break end
                    end
                    local offset = move_offset(plan, normalized)
                    if offset ~= 0 and not reaper.SetMediaItemInfo_Value(part, "D_POSITION", position + offset) then
                        error("Could not move a media item.", 0)
                    end
                end
            end
            for index = 0, reaper.CountTrackEnvelopes(track) - 1 do
                local envelope = reaper.GetTrackEnvelope(track, index)
                if envelope ~= reaper.GetTrackEnvelopeByChunkName(track, "<TEMPOENVEX") then
                    move_envelope(envelope, plan, cuts, sample_rate)
                end
            end
        end
        for _, marker in ipairs(markers) do
            local offset = move_offset(plan, marker.position)
            if not reaper.SetProjectMarkerByIndex2(0, marker.index, marker.is_region, marker.position + offset,
                marker.is_region and marker.finish + offset or 0, marker.id, marker.name, marker.color,
                marker.name == "" and 3 or 2) then
                error("Could not move a project marker or region.", 0)
            end
        end
        reaper.SetProjectMarkerByIndex2(0, -1, false, 0, 0, -1, "", 0, 2)
    end)
    if not ok then
        local restored = true
        for _, snapshot in ipairs(snapshots) do
            if not reaper.SetTrackStateChunk(snapshot.track, snapshot.chunk, false) then restored = false end
        end
        for _, marker in ipairs(markers) do
            if not reaper.SetProjectMarkerByIndex2(0, marker.index, marker.is_region, marker.position,
                marker.finish, marker.id, marker.name, marker.color, marker.name == "" and 3 or 2) then
                restored = false
            end
        end
        reaper.SetProjectMarkerByIndex2(0, -1, false, 0, 0, -1, "", 0, 2)
        return false, message .. (restored and " The move was rolled back."
            or " Restoration failed; use Undo to restore the project.")
    end
    return true
end

-- Collapses `scene`'s whole link chain into a single scene region spanning
-- head.pos to tail.rgnend. Items are already positioned in absolute project
-- time and untouched by this - only the region markers change. Re-scans and
-- matches by position before each marker edit/delete rather than trusting
-- stale enum_idx values, since deleting a marker shifts every later one's
-- enumeration index.
function M.merge_chain(scene, scenes)
    local chain = M.link_chain(scene, scenes or M.scan_scenes())
    if #chain < 2 then return nil end
    local head_pos, tail_rgnend = chain[1].pos, chain[#chain].rgnend

    local function find(pos)
        for _, s in ipairs(M.scan_scenes()) do
            if math.abs(s.pos - pos) < 1e-6 then return s end
        end
    end

    for i = #chain, 2, -1 do
        local s = find(chain[i].pos)
        if s then reaper.DeleteProjectMarkerByIndex(0, s.enum_idx) end
    end

    local head = find(head_pos)
    if head then
        reaper.SetProjectMarkerByIndex2(0, head.enum_idx, true, head.pos, tail_rgnend, head.id,
            M.scene_name(head.label, false), head.color, 0)
    end
    return head and { pos = head.pos, rgnend = tail_rgnend, name = head.name, num = head.num }
end

-- Removes the region, and its items unless keep_items is true; the timeline gap is left in place.
function M.delete_scene(scene, keep_items)
    if not keep_items then
        for t = reaper.CountTracks(0) - 1, 0, -1 do
            local track = reaper.GetTrack(0, t)
            for k = reaper.CountTrackMediaItems(track) - 1, 0, -1 do
                local item = reaper.GetTrackMediaItem(track, k)
                local pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
                if pos >= scene.pos - 1e-9 and pos < scene.rgnend - 1e-9 then
                    reaper.DeleteTrackMediaItem(track, item)
                end
            end
        end
    end
    reaper.DeleteProjectMarkerByIndex(0, scene.enum_idx)
end

local function remove_items_in_range(start_time, end_time)
    local epsilon = 1e-9
    local sample_rate = 48000
    if type(reaper.GetSetProjectInfo) == "function" then
        local project_sample_rate = reaper.GetSetProjectInfo(0, "PROJECT_SRATE", 0, false)
        if project_sample_rate and project_sample_rate > 0 then
            sample_rate = project_sample_rate
        end
    end
    local sample_duration = 1 / sample_rate
    local function split_failure_message(track_index, entry, item, split_pos)
        local item_start = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
        local item_end = item_start + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
        local locked = reaper.GetMediaItemInfo_Value(item, "C_LOCK") or 0
        return string.format("Track %d, item %d (%.6f-%.6f s) could not be split at %.6f s (C_LOCK=%d).",
            track_index + 1, entry.index, item_start, item_end, split_pos, locked)
    end

    for track_index = reaper.CountTracks(0) - 1, 0, -1 do
        local track = reaper.GetTrack(0, track_index)
        local items = {}
        for item_index = 0, reaper.CountTrackMediaItems(track) - 1 do
            items[#items + 1] = {
                item = reaper.GetTrackMediaItem(track, item_index),
                index = item_index + 1,
            }
        end

        for _, entry in ipairs(items) do
            local item = entry.item
            local item_start = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
            local item_end = item_start + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
            if item_start < end_time - epsilon and item_end > start_time + epsilon then
                if item_end > end_time + epsilon then
                    if not reaper.SplitMediaItem(item, end_time) then
                        return false, split_failure_message(track_index, entry, item, end_time)
                    end
                end
                local overlapping_item = item
                if item_start < start_time - epsilon and start_time - item_start >= sample_duration then
                    overlapping_item = reaper.SplitMediaItem(item, start_time)
                    if not overlapping_item then
                        return false, split_failure_message(track_index, entry, item, start_time)
                    end
                end
                reaper.DeleteTrackMediaItem(track, overlapping_item)
            end
        end
    end
    return true
end

function M.is_playing()
    return (reaper.GetPlayState() & 1) == 1
end

function M.is_recording()
    return (reaper.GetPlayState() & 4) ~= 0
end

function M.latest_midi_input_sequence()
    if type(reaper.MIDI_GetRecentInputEvent) ~= "function" then return 0 end
    local sequence = reaper.MIDI_GetRecentInputEvent(0)
    return sequence or 0
end

function M.recent_midi_input_events_after(sequence)
    if type(reaper.MIDI_GetRecentInputEvent) ~= "function" then
        return {}, sequence or 0
    end

    local events = {}
    local newest = sequence or 0
    local index = 0
    while true do
        local event_sequence, message, _, device, position, loop_count =
            reaper.MIDI_GetRecentInputEvent(index)
        if not event_sequence or event_sequence == 0 or event_sequence <= (sequence or 0) then
            break
        end
        newest = math.max(newest, event_sequence)
        if message and (device & 0x10000) == 0 then
            events[#events + 1] = {
                sequence = event_sequence,
                message = message,
                device = device & 0xffff,
                position = position or -1,
                loop_count = loop_count or -1,
            }
        end
        index = index + 1
    end
    table.sort(events, function(left, right) return left.sequence < right.sequence end)
    return events, newest
end

function M.midi_event_key(message, device)
    if type(message) ~= "string" or #message < 1 then return nil end
    local status = message:byte(1)
    local number = message:byte(2)
    if not status then return nil end
    local kind = status & 0xf0
    local channel = status & 0x0f
    local midi_device = tonumber(device) or 0

    if kind == 0x90 and number and (message:byte(3) or 0) > 0 then
        return table.concat({ "n", midi_device, channel, number }, ":")
    elseif kind == 0xb0 and number and (message:byte(3) or 0) > 0 then
        return table.concat({ "c", midi_device, channel, number }, ":")
    elseif kind == 0xc0 and number then
        return table.concat({ "p", midi_device, channel, number }, ":")
    end
    return nil
end

function M.format_midi_binding(binding)
    if type(binding) ~= "string" then return nil end
    local kind, device, channel, number = binding:match("^([ncp]):(%d+):(%d+):(%d+)$")
    if not kind then return nil end
    device = tonumber(device) or 0
    channel = (tonumber(channel) or 0) + 1
    number = tonumber(number) or 0
    if kind == "n" then
        return string.format("Note %d, ch %d, device %d", number, channel, device)
    elseif kind == "c" then
        return string.format("CC %d, ch %d, device %d", number, channel, device)
    end
    return string.format("Program %d, ch %d, device %d", number + 1, channel, device)
end

local function scene_midi_key(scene)
    local ordinal = type(scene) == "table" and scene.num or scene
    ordinal = tonumber(ordinal)
    if not ordinal then return nil end
    return "midi_scene_" .. tostring(ordinal)
end

M.MIDI_BINDINGS_KEY = "midi_bindings"

local function parse_midi_bindings(value)
    local binding_by_ordinal = {}
    local ordinal_by_binding = {}
    if type(value) ~= "string" or value == "" or value == "[]" then
        return binding_by_ordinal, ordinal_by_binding
    end
    for binding, ordinal in value:gmatch("([^;]+)=([%d]+)") do
        ordinal = tonumber(ordinal)
        if M.format_midi_binding(binding) and ordinal then
            binding_by_ordinal[ordinal] = binding
            ordinal_by_binding[binding] = ordinal
        end
    end
    return binding_by_ordinal, ordinal_by_binding
end

local function read_midi_bindings()
    local value = reaper.GetExtState(M.EXT_SECTION, M.MIDI_BINDINGS_KEY)
    return parse_midi_bindings(value), value
end

local function write_midi_bindings(binding_by_ordinal)
    local ordinals = {}
    for ordinal in pairs(binding_by_ordinal) do
        ordinals[#ordinals + 1] = ordinal
    end
    table.sort(ordinals)
    local entries = {}
    for _, ordinal in ipairs(ordinals) do
        entries[#entries + 1] = binding_by_ordinal[ordinal] .. "=" .. tostring(ordinal)
    end
    reaper.SetExtState(M.EXT_SECTION, M.MIDI_BINDINGS_KEY,
        #entries > 0 and table.concat(entries, ";") or "[]", true)
end

function M.get_scene_midi_binding(scene)
    local key = scene_midi_key(scene)
    if not key then return nil end
    local binding_by_ordinal, bindings_value = read_midi_bindings()
    if bindings_value ~= "" then
        local ordinal = tonumber(type(scene) == "table" and scene.num or scene)
        return ordinal and binding_by_ordinal[ordinal] or nil
    end
    local value = reaper.GetExtState(M.EXT_SECTION, key)
    if value ~= nil and value ~= "" then return value end
    if type(reaper.GetProjExtState) == "function" then
        local retval, value = reaper.GetProjExtState(0, M.EXT_SECTION, key)
        if retval == 1 and value ~= "" then return value end
    end
    return nil
end

function M.set_scene_midi_binding(scene, binding)
    local key = scene_midi_key(scene)
    if not key or not M.format_midi_binding(binding) then return false end
    local ordinal = tonumber(type(scene) == "table" and scene.num or scene)
    if not ordinal then return false end
    local binding_by_ordinal = read_midi_bindings()
    for existing_ordinal, existing_binding in pairs(binding_by_ordinal) do
        if existing_binding == binding or existing_ordinal == ordinal then
            binding_by_ordinal[existing_ordinal] = nil
        end
    end
    binding_by_ordinal[ordinal] = binding
    write_midi_bindings(binding_by_ordinal)
    reaper.DeleteExtState(M.EXT_SECTION, key, false)
    if type(reaper.DeleteProjExtState) == "function" then
        reaper.DeleteProjExtState(0, M.EXT_SECTION, key)
    end
    return true
end

function M.clear_scene_midi_binding(scene)
    local key = scene_midi_key(scene)
    if not key then return false end
    local ordinal = tonumber(type(scene) == "table" and scene.num or scene)
    if ordinal then
        local binding_by_ordinal = read_midi_bindings()
        binding_by_ordinal[ordinal] = nil
        write_midi_bindings(binding_by_ordinal)
    end
    if type(reaper.DeleteProjExtState) == "function" then
        reaper.DeleteProjExtState(0, M.EXT_SECTION, key)
    end
    if type(reaper.DeleteExtState) == "function" then
        reaper.DeleteExtState(M.EXT_SECTION, key, false)
    end
    return true
end

function M.find_scene_for_midi_event(event, scenes)
    if not event or type(scenes) ~= "table" then return nil end
    local key = M.midi_event_key(event.message, event.device)
    if not key then return nil end
    local binding_by_ordinal, bindings_value = read_midi_bindings()
    if bindings_value ~= "" then
        local _, ordinal_by_binding = parse_midi_bindings(bindings_value)
        local ordinal = ordinal_by_binding[key]
        if ordinal then
            for _, scene in ipairs(scenes) do
                if scene.num == ordinal then return scene end
            end
        end
        return nil
    end
    for _, scene in ipairs(scenes) do
        if M.get_scene_midi_binding(scene) == key then return scene end
    end
    return nil
end

function M.wrapped_midi_input_notes(events, scene)
    if not events or not scene or scene.rgnend <= scene.pos then return {} end
    local loop_length = scene.rgnend - scene.pos
    local open_notes = {}
    local wrapped_notes = {}

    for _, event in ipairs(events) do
        local status = event.message:byte(1)
        local pitch = event.message:byte(2)
        local velocity = event.message:byte(3) or 0
        if status and pitch and ((status & 0xf0) == 0x80 or (status & 0xf0) == 0x90) then
            local channel = status & 0x0f
            local key = table.concat({ event.device, channel, pitch }, ":")
            local is_note_on = (status & 0xf0) == 0x90 and velocity > 0
            if is_note_on then
                if event.position >= scene.pos and event.position < scene.rgnend then
                    open_notes[key] = open_notes[key] or {}
                    open_notes[key][#open_notes[key] + 1] = {
                        device = event.device,
                        channel = channel,
                        pitch = pitch,
                        velocity = velocity,
                        position = event.position,
                        loop_count = event.loop_count,
                    }
                end
            else
                local queued = open_notes[key]
                if queued then
                    for note_index, note_on in ipairs(queued) do
                        local loop_delta = event.loop_count - note_on.loop_count
                        if loop_delta > 0 and event.position >= scene.pos
                            and event.position < scene.rgnend then
                            local remaining = (loop_delta - 1) * loop_length
                                + event.position - scene.pos
                            if remaining > 0 then
                                wrapped_notes[#wrapped_notes + 1] = {
                                    device = note_on.device,
                                    channel = note_on.channel,
                                    pitch = note_on.pitch,
                                    velocity = note_on.velocity,
                                    start_position = note_on.position,
                                    remaining_seconds = remaining,
                                }
                            end
                            table.remove(queued, note_index)
                            break
                        end
                    end
                    if #queued == 0 then open_notes[key] = nil end
                end
            end
        end
    end
    return wrapped_notes
end

function M.cursor_position()
    if M.is_playing() then return reaper.GetPlayPosition() end
    return reaper.GetCursorPosition()
end

function M.scene_at(time, scenes)
    scenes = scenes or M.scan_scenes()
    local best
    for _, s in ipairs(scenes) do
        if time >= s.pos and time < s.rgnend then return s end
        if time >= s.rgnend and (not best or s.pos > best.pos) then best = s end
    end
    return best
end

-- Prefers the scene that was last explicitly selected while the cursor is
-- still inside it, since resolving purely by position is ambiguous whenever
-- regions overlap. Falls back to plain position lookup once it has ended.
function M.active_scene(scenes)
    scenes = scenes or M.scan_scenes()
    local cursor = M.cursor_position()
    local active_id = tonumber(reaper.GetExtState(M.EXT_SECTION, "active_id"))
    if active_id then
        for _, s in ipairs(scenes) do
            if s.id == active_id and cursor >= s.pos and cursor < s.rgnend then
                return s
            end
        end
    end
    local active_start, active_end = M.get_active_range()
    if active_start and cursor >= active_start - 1e-9 and cursor < active_end then
        for _, s in ipairs(scenes) do
            if math.abs(s.pos - active_start) < 1e-6 and math.abs(s.rgnend - active_end) < 1e-6 then
                return s
            end
        end
    end
    return M.scene_at(cursor, scenes)
end

-- -------------------------------------------------------------- transport

-- Sets loop points + repeat without moving the play cursor, and locks the engine
-- off auto-follow until playback actually reaches this scene.
function M.set_loop_to(scene, lock)
    reaper.GetSet_LoopTimeRange2(0, true, true, scene.pos, scene.rgnend, false)
    reaper.GetSetRepeat(M.get_config().auto_repeat and 1 or 0)
    M.set_active_scene(scene)
    if lock ~= false then
        reaper.SetExtState(M.EXT_SECTION, "pending_start", tostring(scene.pos), false)
        reaper.SetExtState(M.EXT_SECTION, "pending_end", tostring(scene.rgnend), false)
        reaper.SetExtState(M.EXT_SECTION, "pending_cursor", tostring(reaper.GetCursorPosition()), false)
    else
        M.clear_pending()
        M.set_active_range(scene.pos, scene.rgnend)
    end
end

-- Remembers which scene the loop is meant to be on right now, so the engine's
-- auto-follow can stay put while the cursor is inside it instead of re-picking
-- via scene_at every poll - which is ambiguous whenever regions overlap (e.g.
-- a nested scene sharing its start with the first scene it wraps).
function M.set_active_range(pos, rgnend)
    reaper.SetExtState(M.EXT_SECTION, "active_start", tostring(pos), false)
    reaper.SetExtState(M.EXT_SECTION, "active_end", tostring(rgnend), false)
end

function M.set_active_scene(scene)
    if scene and scene.id then
        reaper.SetExtState(M.EXT_SECTION, "active_id", tostring(scene.id), false)
    end
end

function M.get_active_range()
    local s = tonumber(reaper.GetExtState(M.EXT_SECTION, "active_start"))
    local e = tonumber(reaper.GetExtState(M.EXT_SECTION, "active_end"))
    if not s or not e then return nil end
    return s, e
end

function M.get_pending()
    local s = tonumber(reaper.GetExtState(M.EXT_SECTION, "pending_start"))
    local e = tonumber(reaper.GetExtState(M.EXT_SECTION, "pending_end"))
    if not s or not e then return nil end
    return { pos = s, rgnend = e, cursor = tonumber(reaper.GetExtState(M.EXT_SECTION, "pending_cursor")) or 0 }
end

function M.clear_pending()
    reaper.DeleteExtState(M.EXT_SECTION, "pending_start", false)
    reaper.DeleteExtState(M.EXT_SECTION, "pending_end", false)
    reaper.DeleteExtState(M.EXT_SECTION, "pending_cursor", false)
end

function M.wait_for_scene(scene, scenes)
    if not M.is_playing() then
        M.jump_to(scene, scenes)
        return
    end

    scenes = scenes or M.scan_scenes()
    local current = M.active_scene(scenes)
    if not current then
        M.jump_to(scene, scenes)
        return
    end

    M.set_next_scene(scene)
    local current_start, current_end = M.chain_bounds(current, scenes)
    local last_bar = M.measure_start_time(M.measure_at(current_end - 1e-9))
    local arm_at = math.max(current_start, last_bar)
    if M.cursor_position() < arm_at then
        M.set_waiting_scene(scene, scenes, arm_at)
        return
    end

    local target_start, target_end = M.chain_bounds(scene, scenes)
    M.clear_waiting_scene()
    M.set_loop_to({ pos = target_start, rgnend = target_end })
    reaper.SetEditCurPos(scene.pos, false, true)
    M.set_active_scene(scene)
end

function M.set_waiting_scene(scene, scenes, arm_at)
    local target_start, target_end = M.chain_bounds(scene, scenes)
    reaper.SetExtState(M.EXT_SECTION, "waiting_start", tostring(target_start), false)
    reaper.SetExtState(M.EXT_SECTION, "waiting_end", tostring(target_end), false)
    reaper.SetExtState(M.EXT_SECTION, "waiting_pos", tostring(scene.pos), false)
    reaper.SetExtState(M.EXT_SECTION, "waiting_id", tostring(scene.id or ""), false)
    reaper.SetExtState(M.EXT_SECTION, "waiting_arm_at", tostring(arm_at), false)
end

function M.get_waiting_scene()
    local start = tonumber(reaper.GetExtState(M.EXT_SECTION, "waiting_start"))
    local stop = tonumber(reaper.GetExtState(M.EXT_SECTION, "waiting_end"))
    local pos = tonumber(reaper.GetExtState(M.EXT_SECTION, "waiting_pos"))
    local arm_at = tonumber(reaper.GetExtState(M.EXT_SECTION, "waiting_arm_at"))
    if not start or not stop or not pos or not arm_at then return nil end
    return {
        start = start,
        rgnend = stop,
        pos = pos,
        id = tonumber(reaper.GetExtState(M.EXT_SECTION, "waiting_id")),
        arm_at = arm_at,
    }
end

function M.clear_waiting_scene()
    reaper.DeleteExtState(M.EXT_SECTION, "waiting_start", false)
    reaper.DeleteExtState(M.EXT_SECTION, "waiting_end", false)
    reaper.DeleteExtState(M.EXT_SECTION, "waiting_pos", false)
    reaper.DeleteExtState(M.EXT_SECTION, "waiting_id", false)
    reaper.DeleteExtState(M.EXT_SECTION, "waiting_arm_at", false)
end

function M.set_next_scene(scene)
    reaper.SetExtState(M.EXT_SECTION, "next_scene_id", tostring(scene.id or ""), false)
end

function M.get_next_scene_id()
    return tonumber(reaper.GetExtState(M.EXT_SECTION, "next_scene_id"))
end

function M.clear_next_scene()
    reaper.DeleteExtState(M.EXT_SECTION, "next_scene_id", false)
end

-- ---------------------------------------------------------------- queueing

-- Switches to a scene immediately; smooth seek (if enabled) gives it a quantized
-- feel without the engine having to poll for a future fire time.
function M.queue_scene(scene)
    M.jump_to(scene)
end

function M.engine_running()
    return reaper.GetExtState(M.EXT_SECTION, "engine_running") == "1"
end

-- Registers the engine action if it isn't in the action list yet, then runs it.
function M.start_engine(script_dir)
    local path = script_dir .. "Scenery - Engine (toggle).lua"
    local command = reaper.AddRemoveReaScript(true, 0, path, true)
    if command == 0 then
        reaper.MB("Could not find \"Scenery - Engine (toggle).lua\" next to this script.",
            "Scenery", 0)
        return false
    end
    reaper.Main_OnCommand(command, 0)
    return true
end

-- Shared by the launcher's Rec button and the standalone action. Recording is
-- always toggled immediately; the engine is never started implicitly.
function M.toggle_record(cfg)
    if M.is_recording() then
        if cfg.record_end_of_bar and M.engine_running() then
            local lead_out_bars = cfg.record_lead_out
                and (tonumber(cfg.record_lead_out_bars) or 0.5) or 0
            M.request_quantized_stop(cfg.switch_wait_bars, lead_out_bars)
        else
            reaper.Main_OnCommand(1013, 0)
        end
        return
    end
    reaper.Main_OnCommand(1013, 0)
end

-- Keep recording through the phrase boundary and optional lead-out; the
-- engine's poll loop watches for this and stops.
function M.request_quantized_stop(phrase_bars, lead_out_bars)
    local position = M.cursor_position()
    local measure = M.measure_at(position)
    local phrase_end_measure = next_phrase_end_measure(measure, phrase_bars)
    local measure_start = M.measure_start_time(measure)
    if measure % math.max(1, math.floor(tonumber(phrase_bars) or 1)) == 0
        and position - measure_start <= 0.2 then
        phrase_end_measure = measure
    end
    local target = measure_offset_time(phrase_end_measure, lead_out_bars) + 0.02
    reaper.SetExtState(M.EXT_SECTION, "pending_record_stop", tostring(target), false)
end

function M.record_stop_pending()
    return reaper.GetExtState(M.EXT_SECTION, "pending_record_stop") ~= ""
end

function M.clear_record_stop_pending()
    reaper.DeleteExtState(M.EXT_SECTION, "pending_record_stop", false)
end

-- True once playback has reached (or looped past) the requested stop time -
-- looping past it happens when the bar end coincides with the scene's own
-- loop end, wrapping the play position back to the scene start beforehand.
function M.due_record_stop(play_pos, prev_play_pos)
    local target = tonumber(reaper.GetExtState(M.EXT_SECTION, "pending_record_stop"))
    if not target then return false end
    if not M.is_recording() then
        M.clear_record_stop_pending()
        return false
    end
    if play_pos < target and not (prev_play_pos and play_pos < prev_play_pos) then
        return false
    end
    M.clear_record_stop_pending()
    return true
end

function M.jump_to(scene, scenes)
    M.clear_waiting_scene()
    M.clear_next_scene()
    local start, stop = M.chain_bounds(scene, scenes)
    M.set_loop_to({ pos = start, rgnend = stop }, M.is_playing())
    M.set_active_scene(scene)
    reaper.SetEditCurPos(scene.pos, false, true)
end

-- Switches to a scene the same way the Launcher's single-click does (queues
-- at the next bar/scene boundary if wait_for_scene_end is on and playing,
-- after the current fixed-length phrase if switch_wait_bars is greater than
-- one, or immediately otherwise), and starts the engine if it isn't already
-- running so a queued switch actually fires. Values 0 and 1 therefore both
-- mean immediate switching; values 2+ wait for the next phrase boundary.
-- Shared by the Launcher and the standalone Go to next/previous scene actions
-- so they behave identically.
function M.switch_scene(scene, script_dir, scenes)
    local cfg = M.get_config()
    if cfg.wait_for_scene_end and M.is_playing() then
        M.wait_for_scene(scene, scenes)
    elseif cfg.switch_wait_bars > 1 and M.is_playing() then
        M.wait_bars(scene, scenes, cfg.switch_wait_bars)
    else
        M.queue_scene(scene)
    end
    if not M.engine_running() then M.start_engine(script_dir) end
end

-- Alternative to wait_for_scene: arms at the end of the current `bars`-bar
-- phrase. Phrases are aligned to the project start, so a value of 4 groups
-- bars 1-4, 5-8, 9-12, and so on. Reuses the same waiting-scene/arm_at
-- polling in the Engine.
function M.wait_bars(scene, scenes, bars)
    if not M.is_playing() then
        M.jump_to(scene, scenes)
        return
    end
    scenes = scenes or M.scan_scenes()
    M.set_next_scene(scene)
    local current_measure = M.measure_at(M.cursor_position())
    local phrase_end_measure = next_phrase_end_measure(current_measure, bars)
    local arm_measure = phrase_end_measure
    if M.get_smooth_seek() then
        arm_measure = arm_measure - 1
    end
    local arm_at = M.measure_start_time(arm_measure)
    M.set_waiting_scene(scene, scenes, arm_at)
end

function M.beats_until(target)
    local _, _, _, from = reaper.TimeMap2_timeToBeats(0, M.cursor_position())
    local _, _, _, to = reaper.TimeMap2_timeToBeats(0, target)
    return math.max(0, to - from)
end

-- ---------------------------------------------------------------- scenes

-- The new scene's default name is derived purely from how many scene
-- regions currently exist, regardless of what those existing regions are
-- named - so a user free-renaming regions in the Region Manager doesn't
-- disrupt numbering of ones created afterwards via Scenery actions.
-- If that name is already taken (e.g. a region was manually renamed to
-- "Scene 10" ahead of time), " - 1", " - 2", etc. are appended until unique.
local function unique_scene_name(base, scenes)
    local taken = {}
    for _, s in ipairs(scenes) do taken[s.name] = true end
    if not taken[base] then return base end
    local n = 1
    while taken[base .. " - " .. n] do n = n + 1 end
    return base .. " - " .. n
end

function M.create_scene(bars)
    local cfg = M.get_config()
    local scenes = M.scan_scenes()
    local start = (#scenes > 0) and scenes[#scenes].rgnend or M.snap_to_bar(0)
    local stop = M.bars_to_time(start, bars)
    local name = unique_scene_name(M.SCENE_PREFIX .. " " .. (#scenes + 1), scenes)
    reaper.AddProjectMarker2(0, true, start, stop, name, -1, M.region_color(cfg))
    return { pos = start, rgnend = stop, name = name, num = #scenes + 1 }
end

-- Creates a scene at the configured default bar length, tiling the source
-- content to fill it (or trimming it, if the default is shorter).
local function shift_project_time(start, amount)
    local markers = {}
    local marker_index = 0
    while true do
        local retval, isrgn, pos, rgnend, name, id, color = reaper.EnumProjectMarkers3(0, marker_index)
        if retval == 0 then break end
        if pos >= start - 1e-9 then
            markers[#markers + 1] = {
                enum_idx = marker_index, isrgn = isrgn, pos = pos, rgnend = rgnend,
                name = name, id = id, color = color,
            }
        end
        marker_index = marker_index + 1
    end

    local items = {}
    for track_index = 0, reaper.CountTracks(0) - 1 do
        local track = reaper.GetTrack(0, track_index)
        for item_index = 0, reaper.CountTrackMediaItems(track) - 1 do
            local item = reaper.GetTrackMediaItem(track, item_index)
            local pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
            if pos >= start - 1e-9 then items[#items + 1] = item end
        end
    end

    for _, marker in ipairs(markers) do
        local current_index = 0
        while true do
            local retval, _, _, _, _, id = reaper.EnumProjectMarkers3(0, current_index)
            if retval == 0 then break end
            if id == marker.id then
                reaper.SetProjectMarkerByIndex2(0, current_index, marker.isrgn,
                    marker.pos + amount, marker.isrgn and marker.rgnend + amount or 0,
                    marker.id, marker.name, marker.color, 0)
                break
            end
            current_index = current_index + 1
        end
    end
    for _, item in ipairs(items) do
        local pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
        reaper.SetMediaItemInfo_Value(item, "D_POSITION", pos + amount)
    end

    local tracks = {}
    for track_index = 0, reaper.CountTracks(0) - 1 do
        tracks[#tracks + 1] = reaper.GetTrack(0, track_index)
    end
    local master = reaper.GetMasterTrack(0)
    if master then tracks[#tracks + 1] = master end
    for _, track in ipairs(tracks) do
        for envelope_index = 0, reaper.CountTrackEnvelopes(track) - 1 do
            local envelope = reaper.GetTrackEnvelope(track, envelope_index)
            for point_index = reaper.CountEnvelopePointsEx(envelope, -1) - 1, 0, -1 do
                local _, point_time = reaper.GetEnvelopePointEx(envelope, -1, point_index)
                if point_time >= start - 1e-9 then
                    reaper.SetEnvelopePointEx(envelope, -1, point_index, point_time + amount,
                        nil, nil, nil, nil, true)
                end
            end
            reaper.Envelope_SortPointsEx(envelope, -1)

            local automation_items = automation_snapshot(envelope)
            for _, item in ipairs(automation_items) do
                if item.D_POSITION >= start - 1e-9 then
                    local index = find_automation_item(envelope, item)
                    reaper.GetSetAutomationItemInfo(envelope, index, "D_POSITION", item.D_POSITION + amount, true)
                    item.D_POSITION = item.D_POSITION + amount
                end
            end
        end
    end
end

function M.delete_scene_and_shift(scene)
    local shift = scene.pos - scene.rgnend
    local succeeded, error_message = remove_items_in_range(scene.pos, scene.rgnend)
    if not succeeded then return false, error_message end
    M.delete_scene(scene, true)
    shift_project_time(scene.rgnend, shift)
    return true
end

local function create_scene_at(start, bars, scenes)
    local stop = M.bars_to_time(start, bars)
    local name = unique_scene_name(M.SCENE_PREFIX .. " " .. (#scenes + 1), scenes)
    reaper.AddProjectMarker2(0, true, start, stop, name, -1, M.region_color(M.get_config()))
    return { pos = start, rgnend = stop, name = name, num = #scenes + 1 }
end

function M.insert_scene_after(source, bars)
    local scenes = M.scan_scenes()
    local start = source.rgnend
    local stop = M.bars_to_time(start, bars)
    shift_project_time(start, stop - start)
    return create_scene_at(start, bars, scenes)
end

local function is_audio_item(item)
    local take = reaper.GetActiveTake(item)
    return take and not reaper.TakeIsMIDI(take)
end

local function leadout_crossfade(item, boundary)
    if not is_audio_item(item) then return nil end
    local pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
    local item_end = pos + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
    local overhang = item_end - boundary
    if pos >= boundary - 1e-9 or overhang <= 1e-9 then return nil end

    local fade_out = reaper.GetMediaItemInfo_Value(item, "D_FADEOUTLEN")
    if fade_out + 1e-9 < overhang then return nil end
    return { start = boundary, length = overhang }
end

local function add_crossfade(crossfades, track, crossfade)
    local existing = crossfades[track]
    if not existing or crossfade.length > existing.length then
        crossfades[track] = crossfade
    end
end

local function crossfades_at_boundary(boundary)
    local crossfades = {}
    for track_index = 0, reaper.CountTracks(0) - 1 do
        local track = reaper.GetTrack(0, track_index)
        for item_index = 0, reaper.CountTrackMediaItems(track) - 1 do
            local item = reaper.GetTrackMediaItem(track, item_index)
            local crossfade = leadout_crossfade(item, boundary)
            if crossfade then add_crossfade(crossfades, track, crossfade) end
        end
    end
    return crossfades
end

local function crossfades_for_tile(source_crossfades, source_end, dest_start)
    local crossfades = {}
    for track, crossfade in pairs(source_crossfades) do
        crossfades[track] = {
            start = dest_start + crossfade.start - source_end,
            length = crossfade.length,
        }
    end
    return crossfades
end

local function source_items_in_range(start_time, end_time)
    local source_items = {}
    for track_index = 0, reaper.CountTracks(0) - 1 do
        local track = reaper.GetTrack(0, track_index)
        local items = {}
        for item_index = 0, reaper.CountTrackMediaItems(track) - 1 do
            local item = reaper.GetTrackMediaItem(track, item_index)
            local pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
            local item_end = pos + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
            if pos < end_time - 1e-9 and item_end > start_time + 1e-9 then
                items[#items + 1] = item
            end
        end
        source_items[track] = items
    end
    return source_items
end

local function occupied_tracks_in_range(start_time, end_time)
    local occupied = {}
    for track_index = 0, reaper.CountTracks(0) - 1 do
        local track = reaper.GetTrack(0, track_index)
        for item_index = 0, reaper.CountTrackMediaItems(track) - 1 do
            local item = reaper.GetTrackMediaItem(track, item_index)
            local pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
            local item_end = pos + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
            if pos < end_time - 1e-9 and item_end > start_time + 1e-9 then
                occupied[track] = true
                break
            end
        end
    end
    return occupied
end

local function snapshot_envelope_for_copy(envelope, start_time, end_time)
    local snapshot = { points = {}, automation_items = {} }
    for index = 0, reaper.CountEnvelopePointsEx(envelope, -1) - 1 do
        local ok, time, value, shape, tension, selected = reaper.GetEnvelopePointEx(envelope, -1, index)
        if not ok then error("Could not read a track automation point.", 0) end
        if time >= start_time - 1e-9 and time < end_time - 1e-9 then
            snapshot.points[#snapshot.points + 1] = {
                time = time, value = value, shape = shape, tension = tension, selected = selected,
            }
        end
    end
    for index = 0, reaper.CountAutomationItems(envelope) - 1 do
        local item = {}
        for _, property in ipairs(automation_properties) do
            item[property] = reaper.GetSetAutomationItemInfo(envelope, index, property, 0, false)
        end
        if item.D_POSITION < end_time - 1e-9 and item.D_POSITION + item.D_LENGTH > start_time + 1e-9 then
            item.points = {}
            for point_index = 0, reaper.CountEnvelopePointsEx(envelope, index) - 1 do
                local ok, time, value, shape, tension, selected =
                    reaper.GetEnvelopePointEx(envelope, index, point_index)
                if not ok then error("Could not read an automation-item point.", 0) end
                item.points[#item.points + 1] = {
                    time = time, value = value, shape = shape, tension = tension, selected = selected,
                }
            end
            snapshot.automation_items[#snapshot.automation_items + 1] = item
        end
    end
    return snapshot
end

local function snapshot_project_automation(start_time, end_time)
    local tracks = {}
    for index = 0, reaper.CountTracks(0) - 1 do
        tracks[#tracks + 1] = reaper.GetTrack(0, index)
    end
    local master = reaper.GetMasterTrack(0)
    if master then tracks[#tracks + 1] = master end

    local snapshots = {}
    for _, track in ipairs(tracks) do
        local envelopes = {}
        for index = 0, reaper.CountTrackEnvelopes(track) - 1 do
            local envelope = reaper.GetTrackEnvelope(track, index)
            local snapshot = snapshot_envelope_for_copy(envelope, start_time, end_time)
            if #snapshot.points > 0 or #snapshot.automation_items > 0 then
                envelopes[#envelopes + 1] = { envelope = envelope, snapshot = snapshot }
            end
        end
        if #envelopes > 0 then snapshots[#snapshots + 1] = { track = track, envelopes = envelopes } end
    end
    return snapshots
end

local function set_automation_item_properties(envelope, index, item, position, length, start_offset)
    for _, property in ipairs({ "D_PLAYRATE", "D_BASELINE", "D_AMPLITUDE", "D_LOOPSRC", "D_UISEL", "D_MUTE" }) do
        reaper.GetSetAutomationItemInfo(envelope, index, property, item[property], true)
    end
    reaper.GetSetAutomationItemInfo(envelope, index, "D_STARTOFFS", start_offset, true)
    reaper.GetSetAutomationItemInfo(envelope, index, "D_LENGTH", length, true)
    reaper.GetSetAutomationItemInfo(envelope, index, "D_POSITION", position, true)
end

local function remove_automation_items_in_range(envelope, start_time, end_time)
    local items = automation_snapshot(envelope)
    for index = #items, 1, -1 do
        local item = items[index]
        local position = item.D_POSITION
        local finish = position + item.D_LENGTH
        if position < end_time - 1e-9 and finish > start_time + 1e-9 then
            local left_length = math.max(0, start_time - position)
            local right_length = math.max(0, finish - end_time)
            if left_length > 1e-9 then
                local item_index = find_automation_item(envelope, item)
                set_automation_item_properties(envelope, item_index, item, position, left_length, item.D_STARTOFFS)
            elseif right_length <= 1e-9 then
                reaper.DeleteAutomationItem(envelope, find_automation_item(envelope, item))
            end
            if right_length > 1e-9 then
                local right_position = end_time
                local right_start_offset = item.D_STARTOFFS + (right_position - position) * item.D_PLAYRATE
                if left_length > 1e-9 then
                    local right_index = reaper.InsertAutomationItem(envelope, item.D_POOL_ID, right_position, right_length)
                    if right_index < 0 then error("REAPER refused an automation-item split.", 0) end
                    set_automation_item_properties(envelope, right_index, item, right_position, right_length,
                        right_start_offset)
                else
                    local item_index = find_automation_item(envelope, item)
                    set_automation_item_properties(envelope, item_index, item, right_position, right_length,
                        right_start_offset)
                end
            end
        end
    end
end

local function clear_automation_points_in_range(envelope, start_time, end_time)
    for index = reaper.CountEnvelopePointsEx(envelope, -1) - 1, 0, -1 do
        local _, time = reaper.GetEnvelopePointEx(envelope, -1, index)
        if time >= start_time - 1e-9 and time < end_time - 1e-9 then
            if not reaper.DeleteEnvelopePointEx(envelope, -1, index) then
                error("Could not replace track automation.", 0)
            end
        end
    end
end

local function prepare_automation_copy(snapshots, start_time, end_time, skip_tracks)
    for _, track_snapshot in ipairs(snapshots) do
        if not skip_tracks[track_snapshot.track] then
            for _, envelope_snapshot in ipairs(track_snapshot.envelopes) do
                clear_automation_points_in_range(envelope_snapshot.envelope, start_time, end_time)
                remove_automation_items_in_range(envelope_snapshot.envelope, start_time, end_time)
            end
        end
    end
end

local function copy_automation_tile(snapshots, source_start, source_end, dest_start, dest_end, skip_tracks,
    link_pools)
    for _, track_snapshot in ipairs(snapshots) do
        if not skip_tracks[track_snapshot.track] then
            for _, envelope_snapshot in ipairs(track_snapshot.envelopes) do
                local envelope = envelope_snapshot.envelope
                for _, point in ipairs(envelope_snapshot.snapshot.points) do
                    local position = dest_start + point.time - source_start
                    if position < dest_end - 1e-9 then
                        reaper.InsertEnvelopePointEx(envelope, -1, position, point.value, point.shape,
                            point.tension, point.selected or false, true)
                    end
                end
                for _, item in ipairs(envelope_snapshot.snapshot.automation_items) do
                    local source_item_start = item.D_POSITION
                    local source_item_end = source_item_start + item.D_LENGTH
                    local clipped_start = math.max(source_item_start, source_start)
                    local clipped_end = math.min(source_item_end, source_end)
                    local position = dest_start + clipped_start - source_start
                    local length = math.min(clipped_end - clipped_start, dest_end - position)
                    if length > 1e-9 then
                        local pool_id = link_pools and item.D_POOL_ID or -1
                        local index = reaper.InsertAutomationItem(envelope, pool_id, position, length)
                        if index < 0 then error("REAPER refused to copy an automation item.", 0) end
                        local start_offset = item.D_STARTOFFS + (clipped_start - source_item_start) * item.D_PLAYRATE
                        set_automation_item_properties(envelope, index, item, position, length, start_offset)
                        if not link_pools then
                            for _, point in ipairs(item.points) do
                                if point.time >= clipped_start - 1e-9 and point.time < clipped_start + length - 1e-9 then
                                    local point_time = position + point.time - clipped_start
                                    reaper.InsertEnvelopePointEx(envelope, index, point_time, point.value,
                                        point.shape, point.tension, point.selected or false, true)
                                end
                            end
                            reaper.Envelope_SortPointsEx(envelope, index)
                        end
                    end
                end
                reaper.Envelope_SortPointsEx(envelope, -1)
            end
        end
    end
end

local function clear_items_in_range(start_time, end_time, preserved_tracks)
    local incoming_crossfades = {}
    for track_index = 0, reaper.CountTracks(0) - 1 do
        local track = reaper.GetTrack(0, track_index)
        if not (preserved_tracks and preserved_tracks[track]) then
            local overlapping = {}
            for item_index = 0, reaper.CountTrackMediaItems(track) - 1 do
                local item = reaper.GetTrackMediaItem(track, item_index)
                local pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
                local item_end = pos + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
                if pos < end_time - 1e-9 and item_end > start_time + 1e-9 then
                    local crossfade = pos < start_time - 1e-9 and leadout_crossfade(item, start_time)
                    if crossfade then
                        add_crossfade(incoming_crossfades, track, crossfade)
                    else
                        overlapping[#overlapping + 1] = item
                    end
                end
            end

            for _, item in ipairs(overlapping) do
                local pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
                if pos < start_time - 1e-9 then
                    item = reaper.SplitMediaItem(item, start_time)
                end
                if item then
                    pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
                    local item_end = pos + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
                    if pos < end_time - 1e-9 then
                        if item_end > end_time + 1e-9 and not reaper.SplitMediaItem(item, end_time) then
                            item = nil
                        end
                        if item then reaper.DeleteTrackMediaItem(track, item) end
                    end
                end
            end
        end
    end
    return incoming_crossfades
end

function M.duplicate_scene(source, copy_fn)
    local cfg = M.get_config()
    local bars = cfg.default_bars
    local source_items = source_items_in_range(source.pos, source.rgnend)
    local source_crossfades = crossfades_at_boundary(source.rgnend)
    local automation = cfg.copy_automation and snapshot_project_automation(source.pos, source.rgnend) or {}
    local scene = cfg.insert_after_current and M.insert_scene_after(source, bars) or M.create_scene(bars)
    local unit = source.rgnend - source.pos
    copy_fn = copy_fn or M.copy_items
    local skip_tracks = {}
    for guid in cfg.skip_track_guids:gmatch("[^|]+") do
        for track_index = 0, reaper.CountTracks(0) - 1 do
            local track = reaper.GetTrack(0, track_index)
            if reaper.GetTrackGUID(track) == guid then skip_tracks[track] = true end
        end
    end
    local incoming_crossfades = {}
    if cfg.skip_occupied_tracks then
        for track in pairs(occupied_tracks_in_range(scene.pos, scene.rgnend)) do
            skip_tracks[track] = true
        end
    else
        incoming_crossfades = clear_items_in_range(scene.pos, scene.rgnend, skip_tracks)
    end
    prepare_automation_copy(automation, scene.pos, scene.rgnend, skip_tracks)
    local link_automation_pools = copy_fn == M.copy_items_linked
    if unit <= 1e-9 then
        copy_fn(source.pos, source.rgnend, scene.pos, scene.rgnend, skip_tracks,
            incoming_crossfades, source_items)
        copy_automation_tile(automation, source.pos, source.rgnend, scene.pos, scene.rgnend, skip_tracks,
            link_automation_pools)
        return scene
    end
    local dest = scene.pos
    local first_tile = true
    while dest < scene.rgnend - 1e-9 do
        local tile_end = math.min(dest + unit, scene.rgnend)
        local crossfades = first_tile and incoming_crossfades
            or crossfades_for_tile(source_crossfades, source.rgnend, dest)
        copy_fn(source.pos, source.rgnend, dest, tile_end, skip_tracks, crossfades, source_items)
        copy_automation_tile(automation, source.pos, source.rgnend, dest, tile_end, skip_tracks,
            link_automation_pools)
        dest = dest + unit
        first_tile = false
    end
    return scene
end

-- ----------------------------------------------------------------- items

local function rewrite_chunk_field(chunk, tag, link_pool)
    return (chunk:gsub("\n([ \t]*)" .. tag .. "(%s+{[^}]*})", function(indent, suffix)
        if link_pool and (tag == "IGUID" or tag == "POOLEDEVTS") then
            return "\n" .. indent .. tag .. suffix
        end
        return "\n" .. indent .. tag .. " " .. reaper.genGuid("")
    end))
end

local function source_chunk(item, link_pool)
    local ok, chunk = reaper.GetItemStateChunk(item, "", false)
    if not ok then return nil end
    chunk = rewrite_chunk_field(chunk, "GUID", link_pool)
    chunk = rewrite_chunk_field(chunk, "IGUID", link_pool)
    return rewrite_chunk_field(chunk, "POOLEDEVTS", link_pool)
end

local function item_guid(item)
    local ok, guid = reaper.GetSetMediaItemInfo_String(item, "GUID", "", false)
    if not ok or guid == "" then return nil end
    return guid
end

function M.snapshot_item_guids()
    local guids = {}
    for t = 0, reaper.CountTracks(0) - 1 do
        local track = reaper.GetTrack(0, t)
        for k = 0, reaper.CountTrackMediaItems(track) - 1 do
            local item = reaper.GetTrackMediaItem(track, k)
            local guid = item_guid(item)
            if guid then guids[guid] = true end
        end
    end
    return guids
end

-- With both lead options off, the captured bar-aligned span is duplicated across
-- the scene as linked pooled copies. B_LOOPSRC isn't used because its repeat
-- unit follows the take's own extents, not D_LENGTH.
local linked_chunk

local function midi_notes_crossing_boundary(item, boundary)
    local take = reaper.GetActiveTake(item)
    if not take or not reaper.TakeIsMIDI(take) then return {} end

    local boundary_ppq = reaper.MIDI_GetPPQPosFromProjTime(take, boundary)
    local _, note_count = reaper.MIDI_CountEvts(take)
    local notes = {}
    for note_index = 0, note_count - 1 do
        local ok, selected, muted, start_ppq, end_ppq, channel, pitch, velocity =
            reaper.MIDI_GetNote(take, note_index)
        if ok and start_ppq < boundary_ppq - 1e-6 and end_ppq >= boundary_ppq - 1e-6 then
            local remaining_ppq = end_ppq > boundary_ppq + 1e-6
                and end_ppq - boundary_ppq
                or end_ppq - start_ppq
            notes[#notes + 1] = {
                selected = selected,
                muted = muted,
                remaining_ppq = remaining_ppq,
                channel = channel,
                pitch = pitch,
                velocity = velocity,
            }
        end
    end
    return notes
end

local function apply_midi_boundary_notes(notes, item, phrase_start, target_take)
    if #notes == 0 then return 0 end
    local take = target_take or reaper.GetActiveTake(item)
    if not take or not reaper.TakeIsMIDI(take) then return 0 end

    local start_ppq = reaper.MIDI_GetPPQPosFromProjTime(take, phrase_start)
    local changed = false
    local changed_count = 0
    for _, note in ipairs(notes) do
        local end_ppq = start_ppq + note.remaining_ppq
        local _, note_count = reaper.MIDI_CountEvts(take)
        local matching_index
        local matching_end
        for note_index = 0, note_count - 1 do
            local ok, _, _, existing_start, existing_end, channel, pitch =
                reaper.MIDI_GetNote(take, note_index)
            if ok and math.abs(existing_start - start_ppq) <= 1
                and channel == note.channel and pitch == note.pitch then
                matching_index = note_index
                matching_end = existing_end
                break
            end
        end

        if matching_index then
            if matching_end < end_ppq - 1e-6 then
                reaper.MIDI_SetNote(take, matching_index, nil, nil, nil, end_ppq,
                    nil, nil, nil, true)
                changed = true
                changed_count = changed_count + 1
            end
        else
            reaper.MIDI_InsertNote(take, note.selected, note.muted, start_ppq, end_ppq,
                note.channel, note.pitch, note.velocity, true)
            changed = true
            changed_count = changed_count + 1
        end
    end
    if changed then reaper.MIDI_Sort(take) end
    return changed_count
end

local function track_accepts_midi_device(track, device)
    local input = reaper.GetMediaTrackInfo_Value(track, "I_RECINPUT")
    if input < 0 or (input & 4096) == 0 then return false end
    local input_device = (input >> 5) & 63
    return input_device == 63 or input_device == device
end

local function take_scene_note_count(take, scene)
    if not take or not reaper.TakeIsMIDI(take) then return -1 end

    local _, note_count = reaper.MIDI_CountEvts(take)
    local scene_notes = 0
    for note_index = 0, note_count - 1 do
        local ok, _, _, start_ppq, end_ppq = reaper.MIDI_GetNote(take, note_index)
        if ok then
            local start_time = reaper.MIDI_GetProjTimeFromPPQPos(take, start_ppq)
            local end_time = reaper.MIDI_GetProjTimeFromPPQPos(take, end_ppq)
            if start_time < scene.rgnend - 1e-9 and end_time > scene.pos + 1e-9 then
                scene_notes = scene_notes + 1
            end
        end
    end
    return scene_notes
end

local function most_populated_midi_take(item, scene)
    local best_take
    local best_count = -1
    for take_index = 0, reaper.CountTakes(item) - 1 do
        local take = reaper.GetTake(item, take_index)
        local note_count = take_scene_note_count(take, scene)
        if note_count > best_count then
            best_take = take
            best_count = note_count
        end
    end
    return best_take
end

function M.apply_wrapped_midi_notes_to_new_items(existing_guids, scene, wrapped_notes)
    if not existing_guids or not scene or not wrapped_notes or #wrapped_notes == 0 then return 0 end

    local targets = {}
    for track_index = 0, reaper.CountTracks(0) - 1 do
        local track = reaper.GetTrack(0, track_index)
        for item_index = 0, reaper.CountTrackMediaItems(track) - 1 do
            local item = reaper.GetTrackMediaItem(track, item_index)
            local guid_ok, guid = reaper.GetSetMediaItemInfo_String(item, "GUID", "", false)
            local position = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
            local length = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
            local take = most_populated_midi_take(item, scene)
            if guid_ok and guid ~= ""
                and position <= scene.pos + 1e-9 and position + length > scene.pos + 1e-9
                and take and reaper.TakeIsMIDI(take) then
                local candidate = {
                    track = track,
                    item = item,
                    take = take,
                    position = position,
                    is_new = not existing_guids[guid],
                }
                local current = targets[track]
                if not current or (candidate.is_new and not current.is_new)
                    or (candidate.is_new == current.is_new
                        and math.abs(candidate.position - scene.pos)
                            < math.abs(current.position - scene.pos)) then
                    targets[track] = candidate
                end
            end
        end
    end

    local repaired = 0
    for _, target in pairs(targets) do
        local take = target.take
        local notes = {}
        for _, wrapped in ipairs(wrapped_notes) do
            if track_accepts_midi_device(target.track, wrapped.device) then
                local start_ppq = reaper.MIDI_GetPPQPosFromProjTime(take, scene.pos)
                local end_ppq = reaper.MIDI_GetPPQPosFromProjTime(take,
                    scene.pos + wrapped.remaining_seconds)
                notes[#notes + 1] = {
                    selected = false,
                    muted = false,
                    remaining_ppq = end_ppq - start_ppq,
                    channel = wrapped.channel,
                    pitch = wrapped.pitch,
                    velocity = wrapped.velocity,
                }
            end
        end
        repaired = repaired + apply_midi_boundary_notes(notes, target.item, scene.pos, take)
    end
    return repaired
end

local function remove_midi_notes_starting_at_or_after(take, end_time)
    local _, note_count = reaper.MIDI_CountEvts(take)
    local note_indices = {}
    for index = 0, note_count - 1 do
        local ok, _, _, start_ppq = reaper.MIDI_GetNote(take, index)
        if ok and reaper.MIDI_GetProjTimeFromPPQPos(take, start_ppq) >= end_time - 1e-9 then
            note_indices[#note_indices + 1] = index
        end
    end
    for index = #note_indices, 1, -1 do
        reaper.MIDI_DeleteNote(take, note_indices[index])
    end
    if #note_indices > 0 then reaper.MIDI_Sort(take) end
end

local function midi_note_end_after_boundary(take, boundary)
    if not take or not reaper.TakeIsMIDI(take) then return nil end

    local _, note_count = reaper.MIDI_CountEvts(take)
    local latest_end
    for note_index = 0, note_count - 1 do
        local ok, _, _, start_ppq, end_ppq = reaper.MIDI_GetNote(take, note_index)
        if ok then
            local start_time = reaper.MIDI_GetProjTimeFromPPQPos(take, start_ppq)
            local end_time = reaper.MIDI_GetProjTimeFromPPQPos(take, end_ppq)
            if start_time < boundary - 1e-9 and end_time > boundary + 1e-9 then
                latest_end = math.max(latest_end or boundary, end_time)
            end
        end
    end
    return latest_end
end

local function merge_midi_notes_crossing_boundary(take, boundary)
    if not take or not reaper.TakeIsMIDI(take) then return end

    local _, note_count = reaper.MIDI_CountEvts(take)
    local groups = {}
    for note_index = 0, note_count - 1 do
        local ok, selected, muted, start_ppq, end_ppq, channel, pitch, velocity =
            reaper.MIDI_GetNote(take, note_index)
        if ok then
            local start_time = reaper.MIDI_GetProjTimeFromPPQPos(take, start_ppq)
            local end_time = reaper.MIDI_GetProjTimeFromPPQPos(take, end_ppq)
            if start_time < boundary - 1e-9 and end_time > boundary + 1e-9 then
                local key = channel .. ":" .. pitch
                local group = groups[key] or {}
                groups[key] = group
                group[#group + 1] = {
                    index = note_index,
                    selected = selected,
                    muted = muted,
                    start_ppq = start_ppq,
                    end_ppq = end_ppq,
                    channel = channel,
                    pitch = pitch,
                    velocity = velocity,
                }
            end
        end
    end

    local delete_indices = {}
    local changed = false
    for _, group in pairs(groups) do
        if #group > 1 then
            table.sort(group, function(left, right)
                return left.start_ppq < right.start_ppq
            end)
            local first = group[1]
            local merged_end = first.end_ppq
            for index = 2, #group do
                merged_end = math.max(merged_end, group[index].end_ppq)
                delete_indices[#delete_indices + 1] = group[index].index
            end
            reaper.MIDI_SetNote(take, first.index, first.selected, first.muted,
                first.start_ppq, merged_end, first.channel, first.pitch,
                first.velocity, true)
            changed = true
        end
    end
    table.sort(delete_indices, function(left, right) return left > right end)
    for _, note_index in ipairs(delete_indices) do
        reaper.MIDI_DeleteNote(take, note_index)
    end
    if changed then reaper.MIDI_Sort(take) end
end

local function glue_phrase_items(items)
    if #items < 2 then return items[1] end

    local selected_before, item_lookup = {}, {}
    for i = 0, reaper.CountMediaItems(0) - 1 do
        local item = reaper.GetMediaItem(0, i)
        if reaper.IsMediaItemSelected(item) then selected_before[item] = true end
    end

    local was_selected = false
    reaper.SelectAllMediaItems(0, false)
    for _, item in ipairs(items) do
        item_lookup[item] = true
        was_selected = was_selected or selected_before[item] == true
        reaper.SetMediaItemSelected(item, true)
    end
    reaper.Main_OnCommand(40362, 0)

    local outputs = {}
    for i = 0, reaper.CountSelectedMediaItems(0) - 1 do
        local item = reaper.GetSelectedMediaItem(0, i)
        if not item_lookup[item] then outputs[#outputs + 1] = item end
    end
    if #outputs == 0 then
        local surviving_item
        local surviving_count = 0
        for _, item in ipairs(items) do
            if reaper.ValidatePtr2(0, item, "MediaItem*") then
                surviving_item = item
                surviving_count = surviving_count + 1
            end
        end
        if surviving_count == 1 then outputs[1] = surviving_item end
    end

    reaper.SelectAllMediaItems(0, false)
    for item in pairs(selected_before) do
        if reaper.ValidatePtr2(0, item, "MediaItem*") then
            reaper.SetMediaItemSelected(item, true)
        end
    end
    if was_selected then
        for _, output in ipairs(outputs) do
            if reaper.ValidatePtr2(0, output, "MediaItem*") then
                reaper.SetMediaItemSelected(output, true)
            end
        end
    end
    return outputs[1]
end

local function phrase_start_for_recording(pos, scene, phrase_bars, tolerance)
    local measure = M.measure_at(pos)
    local phrase_measure = math.floor(measure / phrase_bars) * phrase_bars
    local phrase_start = M.measure_start_time(phrase_measure)
    if pos > phrase_start + (tolerance or 1e-9) then
        phrase_start = M.measure_start_time(phrase_measure + phrase_bars)
    end
    return math.max(scene.pos, phrase_start)
end

local function create_phrase_item(track, item, phrase_start, phrase_end,
    preserve_lead_in, preserve_lead_out)
    local chunk = source_chunk(item, false)
    if not chunk then return nil end

    local phrase_item = reaper.AddMediaItemToTrack(track)
    if not reaper.SetItemStateChunk(phrase_item, chunk, false) then
        reaper.DeleteTrackMediaItem(track, phrase_item)
        return nil
    end

    local item_pos = reaper.GetMediaItemInfo_Value(phrase_item, "D_POSITION")
    if item_pos < phrase_start - 1e-9 and not preserve_lead_in then
        local right = reaper.SplitMediaItem(phrase_item, phrase_start)
        if not right then
            reaper.DeleteTrackMediaItem(track, phrase_item)
            return nil
        end
        reaper.DeleteTrackMediaItem(track, phrase_item)
        phrase_item = right
    elseif item_pos > phrase_start + 0.2 then
        reaper.DeleteTrackMediaItem(track, phrase_item)
        return nil
    end

    local take = reaper.GetActiveTake(phrase_item)
    local note_end = midi_note_end_after_boundary(take, phrase_end)
    if preserve_lead_out then
        return phrase_item
    elseif note_end then
        remove_midi_notes_starting_at_or_after(take, phrase_end)
        local phrase_pos = reaper.GetMediaItemInfo_Value(phrase_item, "D_POSITION")
        reaper.MIDI_SetItemExtents(phrase_item,
            reaper.TimeMap2_timeToQN(0, phrase_pos),
            reaper.TimeMap2_timeToQN(0, note_end))
    else
        local item_end = reaper.GetMediaItemInfo_Value(phrase_item, "D_POSITION")
            + reaper.GetMediaItemInfo_Value(phrase_item, "D_LENGTH")
        if item_end > phrase_end + 1e-9 then
            local right = reaper.SplitMediaItem(phrase_item, phrase_end)
            if not right then
                reaper.DeleteTrackMediaItem(track, phrase_item)
                return nil
            end
            reaper.DeleteTrackMediaItem(track, right)
        end
    end
    return phrase_item
end

local function backfill_loop_source(track, item, scene, phrase_start, phrase_end,
    preserve_lead_in, preserve_lead_out, phrase_items)
    if phrase_start <= scene.pos + 1e-9 then return end
    local unit = phrase_end - phrase_start
    local item_pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
    local item_end = item_pos + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
    local phrase_item = item
    local temporary_phrase_item = false
    if math.abs(item_pos - phrase_start) > 1e-9 or math.abs(item_end - phrase_end) > 1e-9 then
        phrase_item = create_phrase_item(track, item, phrase_start, phrase_end,
            preserve_lead_in, preserve_lead_out)
        if not phrase_item then
            error("Scenery: Could not prepare the recorded phrase for back-fill.")
        end
        temporary_phrase_item = true
    end

    local dest = phrase_start
    while dest > scene.pos + 1e-9 do
        local chunk = linked_chunk(phrase_item)
        if not chunk then
            if temporary_phrase_item then reaper.DeleteTrackMediaItem(track, phrase_item) end
            error("Scenery: Could not read the recorded phrase for back-fill.")
        end
        local phrase_item_pos = reaper.GetMediaItemInfo_Value(phrase_item, "D_POSITION")
        local anchor = preserve_lead_in and math.max(scene.pos, dest - unit) or dest - unit
        local tile_start = anchor + phrase_item_pos - phrase_start
        local tile = reaper.AddMediaItemToTrack(track)
        if not reaper.SetItemStateChunk(tile, chunk, false) then
            reaper.DeleteTrackMediaItem(track, tile)
            if temporary_phrase_item then reaper.DeleteTrackMediaItem(track, phrase_item) end
            error("Scenery: Could not create a back-fill copy.")
        end
        local retained_tile = tile
        if tile_start < -1e-9 then
            local right = reaper.SplitMediaItem(tile, phrase_item_pos - tile_start)
            if not right then
                reaper.DeleteTrackMediaItem(track, tile)
                if temporary_phrase_item then
                    reaper.DeleteTrackMediaItem(track, phrase_item)
                end
                error("Scenery: Could not trim a back-fill copy at the project start.")
            end
            reaper.DeleteTrackMediaItem(track, tile)
            retained_tile = right
            tile_start = 0
        end
        if not reaper.SetMediaItemInfo_Value(retained_tile, "D_POSITION", tile_start) then
            reaper.DeleteTrackMediaItem(track, retained_tile)
            if temporary_phrase_item then reaper.DeleteTrackMediaItem(track, phrase_item) end
            error("Scenery: Could not position a back-fill copy.")
        end
        if not preserve_lead_in and tile_start < scene.pos - 1e-9 then
            local right = reaper.SplitMediaItem(retained_tile, scene.pos)
            if not right then
                reaper.DeleteTrackMediaItem(track, retained_tile)
                if temporary_phrase_item then
                    reaper.DeleteTrackMediaItem(track, phrase_item)
                end
                error("Scenery: Could not trim a back-fill copy at the scene start.")
            end
            reaper.DeleteTrackMediaItem(track, retained_tile)
            retained_tile = right
        end
        if preserve_lead_in then
            local retained_pos = reaper.GetMediaItemInfo_Value(retained_tile, "D_POSITION")
            reaper.SetMediaItemInfo_Value(retained_tile, "D_SNAPOFFSET",
                math.max(0, anchor - retained_pos))
        end
        phrase_items[#phrase_items + 1] = retained_tile
        dest = math.max(scene.pos, dest - unit)
    end
    if temporary_phrase_item then
        reaper.DeleteTrackMediaItem(track, phrase_item)
    end
end

local function apply_phrase_recording(track, item, pos, scene, cfg, loop_scene)
    local recorded_end = pos + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
    local phrase_bars = math.max(1, cfg.switch_wait_bars)
    local initial_take = reaper.GetActiveTake(item)
    local start_tolerance = cfg.record_backfill and initial_take
        and not reaper.TakeIsMIDI(initial_take) and 0.2 or 1e-9
    -- A stop margin or lead-out beyond the region is not a wrapped phrase.
    -- Only a pickup whose phrase starts at the transport loop end wraps back.
    if pos > scene.pos + 1e-9 and pos < scene.rgnend - 1e-9
        and recorded_end > scene.rgnend + 0.2
        and math.abs(scene.pos - loop_scene.pos) < 1e-9
        and math.abs(scene.rgnend - loop_scene.rgnend) < 1e-9
        and phrase_start_for_recording(pos, scene, phrase_bars, start_tolerance) >= scene.rgnend - 1e-9 then
        local boundary_notes = cfg.record_lead_in and {}
            or midi_notes_crossing_boundary(item, scene.rgnend)
        local right = reaper.SplitMediaItem(item, scene.rgnend)
        if not right then return false end
        if cfg.record_lead_in then
            local lead_in = scene.rgnend - pos
            reaper.SetMediaItemInfo_Value(item, "D_POSITION", scene.pos - lead_in)
            reaper.SetMediaItemInfo_Value(right, "D_POSITION", scene.pos)
            local left = item
            item = glue_phrase_items({ left, right })
            if not item then
                if reaper.ValidatePtr2(0, left, "MediaItem*") then
                    reaper.SetMediaItemInfo_Value(left, "D_POSITION", pos)
                end
                if reaper.ValidatePtr2(0, right, "MediaItem*") then
                    reaper.SetMediaItemInfo_Value(right, "D_POSITION", scene.rgnend)
                end
                return false
            end
            pos = scene.pos - lead_in
        else
            reaper.DeleteTrackMediaItem(track, item)
            item = right
            pos = scene.pos
            reaper.SetMediaItemInfo_Value(item, "D_POSITION", pos)
            apply_midi_boundary_notes(boundary_notes, item, scene.pos)
        end
        reaper.SetMediaItemInfo_Value(item, "D_POSITION", pos)
        recorded_end = pos + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
    end

    local phrase_start = phrase_start_for_recording(pos, scene, phrase_bars, start_tolerance)
    local phrase_end = M.bars_to_time(phrase_start, phrase_bars)
    if cfg.record_end_of_bar then
        local capture_end = M.snap_to_bar(recorded_end, "next", 0.2)
        if cfg.record_lead_out and math.abs(capture_end - scene.rgnend) > 0.2 then
            capture_end = M.measure_start_time(M.measure_at(capture_end)
                - math.ceil(cfg.record_lead_out_bars or 0.5))
        end
        phrase_end = math.max(phrase_end, capture_end)
    else
        local loop_source_end = recorded_end
        if cfg.record_lead_out then
            loop_source_end = offset_time_by_bars(loop_source_end,
                cfg.record_lead_out_bars or 0.5)
        end
        phrase_end = math.max(M.bars_to_time(phrase_start, 1),
            M.snap_to_bar(loop_source_end, "next", 0.2))
    end
    if phrase_end <= phrase_start + 1e-9 then return false end

    if not cfg.record_lead_in and pos < phrase_start - 1e-9 then
        local boundary_notes = midi_notes_crossing_boundary(item, phrase_start)
        local right = reaper.SplitMediaItem(item, phrase_start)
        if not right then return false end
        reaper.DeleteTrackMediaItem(track, item)
        item = right
        pos = phrase_start
        recorded_end = pos + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
        apply_midi_boundary_notes(boundary_notes, item, phrase_start)
    end

    local take = reaper.GetActiveTake(item)
    local is_midi = take and reaper.TakeIsMIDI(take)
    if is_midi then
        if not cfg.record_lead_out then
            remove_midi_notes_starting_at_or_after(take, phrase_end)
        end
    elseif not cfg.record_lead_out and recorded_end > phrase_end + 1e-9 then
        local right = reaper.SplitMediaItem(item, phrase_end)
        if right then reaper.DeleteTrackMediaItem(track, right) end
        recorded_end = math.min(recorded_end, phrase_end)
    end

    local desired_end = phrase_end
    local audio_crossfade = 0
    if cfg.record_lead_out then
        if is_midi then
            desired_end = math.max(recorded_end, phrase_end)
        else
            local lead_out_end = measure_offset_time(M.measure_at(phrase_end),
                cfg.record_lead_out_bars or 0.5)
            desired_end = math.max(phrase_end, math.min(recorded_end, lead_out_end))
            audio_crossfade = desired_end - phrase_end
        end
    end
    if is_midi then
        desired_end = math.max(desired_end,
            midi_note_end_after_boundary(take, phrase_end) or phrase_end)
        reaper.SetMediaItemInfo_Value(item, "B_LOOPSRC", 0)
        local item_end = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
            + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
        if math.abs(item_end - desired_end) > 1e-9 then
            local start_qn = reaper.TimeMap2_timeToQN(0, pos)
            local end_qn = reaper.TimeMap2_timeToQN(0, desired_end)
            reaper.MIDI_SetItemExtents(item, start_qn, end_qn)
        end
    else
        reaper.SetMediaItemInfo_Value(item, "B_LOOPSRC", 0)
        reaper.SetMediaItemLength(item, desired_end - pos, true)
        if audio_crossfade > 0 then
            reaper.SetMediaItemInfo_Value(item, "D_FADEOUTLEN", audio_crossfade)
        end
    end
    reaper.UpdateItemInProject(item)

    local lead_in = cfg.record_lead_in and math.max(0, phrase_start - pos) or 0
    if lead_in > 0 then
        reaper.SetMediaItemInfo_Value(item, "D_SNAPOFFSET", lead_in)
    end
    local unit = phrase_end - phrase_start
    local phrase_items = { item }
    if cfg.record_backfill then
        backfill_loop_source(track, item, scene, phrase_start, phrase_end,
            cfg.record_lead_in, cfg.record_lead_out, phrase_items)
    end
    local dest_anchor = phrase_end
    while dest_anchor < scene.rgnend - 1e-9 do
        local chunk = linked_chunk(item)
        if not chunk then break end
        local tile = reaper.AddMediaItemToTrack(track)
        reaper.SetItemStateChunk(tile, chunk, false)
        phrase_items[#phrase_items + 1] = tile
        local tile_pos = dest_anchor + pos - phrase_start
        reaper.SetMediaItemInfo_Value(tile, "D_POSITION", tile_pos)
        if lead_in > 0 then
            reaper.SetMediaItemInfo_Value(tile, "D_SNAPOFFSET", lead_in)
        end
        if audio_crossfade > 0 and not is_midi then
            reaper.SetMediaItemInfo_Value(tile, "D_FADEINLEN", audio_crossfade)
            reaper.SetMediaItemInfo_Value(tile, "D_FADEOUTLEN", audio_crossfade)
        end
        if not cfg.record_lead_out and tile_pos + reaper.GetMediaItemInfo_Value(tile, "D_LENGTH")
            > scene.rgnend + 1e-9 then
            local right = reaper.SplitMediaItem(tile, scene.rgnend)
            if right then reaper.DeleteTrackMediaItem(track, right) end
        end
        dest_anchor = dest_anchor + unit
    end
    local crosses_phrase_boundary = is_midi
        and midi_note_end_after_boundary(take, phrase_end) ~= nil
    if is_midi and (cfg.record_lead_out or crosses_phrase_boundary) then
        local glued = glue_phrase_items(phrase_items)
        if crosses_phrase_boundary and glued then
            local first_boundary = phrase_start
            while first_boundary - unit >= scene.pos - 1e-9 do
                first_boundary = first_boundary - unit
            end
            local boundary = first_boundary
            while boundary <= scene.rgnend + 1e-9 do
                merge_midi_notes_crossing_boundary(reaper.GetActiveTake(glued), boundary)
                boundary = boundary + unit
            end
        end
    end
    return true
end

local function activate_previous_full_scene_take(item, pos, recorded_end, scene)
    if math.abs(pos - scene.pos) > 1e-9 or recorded_end < scene.rgnend - 0.2 then
        return false
    end

    local take_count = reaper.CountTakes(item)
    if take_count < 2 then return false end
    local previous_take = reaper.GetTake(item, take_count - 2)
    local last_take = reaper.GetTake(item, take_count - 1)
    if previous_take and last_take
        and reaper.TakeIsMIDI(previous_take) and reaper.TakeIsMIDI(last_take) then
        local empty_midi_take = false
        if reaper.TakeIsMIDI(last_take) then
            local _, note_count, cc_count, text_count = reaper.MIDI_CountEvts(last_take)
            empty_midi_take = (note_count or 0) == 0 and (cc_count or 0) == 0
                and (text_count or 0) == 0
        end
        if empty_midi_take then
            local selected_items = {}
            for index = 0, reaper.CountMediaItems(0) - 1 do
                local candidate = reaper.GetMediaItem(0, index)
                if reaper.IsMediaItemSelected(candidate) then
                    selected_items[#selected_items + 1] = candidate
                    reaper.SetMediaItemSelected(candidate, false)
                end
            end
            reaper.SetMediaItemSelected(item, true)
            reaper.SetActiveTake(last_take)
            reaper.Main_OnCommand(40129, 0)
            if reaper.ValidatePtr2(0, item, "MediaItem*") then
                reaper.SetActiveTake(previous_take)
            end
            reaper.SetMediaItemSelected(item, false)
            for _, selected_item in ipairs(selected_items) do
                if reaper.ValidatePtr2(0, selected_item, "MediaItem*") then
                    reaper.SetMediaItemSelected(selected_item, true)
                end
            end
        else
            reaper.SetActiveTake(previous_take)
        end
        return math.abs(recorded_end - scene.rgnend) <= 0.2
    end
    return false
end

local function has_midi_events(item)
    local take = reaper.GetActiveTake(item)
    if not take or not reaper.TakeIsMIDI(take) then return false end
    local _, notes, cc, text = reaper.MIDI_CountEvts(take)
    return (notes or 0) + (cc or 0) + (text or 0) > 0
end

function M.apply_loop_source_to_new_items(existing_guids, scene, scenes, recording_destination)
    if not existing_guids or not scene then return 0 end
    local cfg = M.get_config()

    local targets = {}
    for t = 0, reaper.CountTracks(0) - 1 do
        local track = reaper.GetTrack(0, t)
        for k = 0, reaper.CountTrackMediaItems(track) - 1 do
            local item = reaper.GetTrackMediaItem(track, k)
            local guid = item_guid(item)
            local pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
            local len = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
            local item_scene = scene
            if scenes then
                item_scene = M.scene_at(pos, scenes)
                if not item_scene or pos >= item_scene.rgnend - 1e-9 then
                    item_scene = nil
                    for _, candidate in ipairs(scenes) do
                        if pos < candidate.rgnend - 1e-9
                            and pos + len > candidate.pos + 1e-9 then
                            item_scene = candidate
                            break
                        end
                    end
                end
                if item_scene and recording_destination
                    and pos < recording_destination.pos - 1e-9 then
                    local take = reaper.GetActiveTake(item)
                    local tolerance = cfg.record_backfill and take
                        and not reaper.TakeIsMIDI(take) and 0.2 or 1e-9
                    local phrase_bars = math.max(1, cfg.switch_wait_bars)
                    local source_anchor = phrase_start_for_recording(pos, item_scene,
                        phrase_bars, tolerance)
                    for _, candidate in ipairs(scenes) do
                        if math.abs(candidate.pos - recording_destination.pos) < 1e-9
                            and math.abs(candidate.rgnend - recording_destination.rgnend) < 1e-9
                            and source_anchor >= item_scene.rgnend - 1e-9 then
                            local anchor = phrase_start_for_recording(pos, candidate,
                                phrase_bars, tolerance)
                            local phrase_end = M.bars_to_time(anchor, phrase_bars)
                            if phrase_end <= candidate.rgnend + 1e-9
                                and pos + len >= phrase_end - 0.2 then
                                item_scene = candidate
                            end
                            break
                        end
                    end
                end
            end
            if guid and not existing_guids[guid]
                and item_scene and pos < item_scene.rgnend - 1e-9
                and (pos + len) > item_scene.pos + 1e-9 then
                targets[#targets + 1] = {
                    track = track, item = item, pos = pos, scene = item_scene,
                }
            end
        end
    end

    local skipped_targets = {}
    local empty_wrap_bodies = {}
    local process_recordings = cfg.record_auto_loop or cfg.record_backfill
        or cfg.record_lead_in or cfg.record_lead_out
    for _, tail in ipairs(targets) do
        local tail_end = tail.pos + reaper.GetMediaItemInfo_Value(tail.item, "D_LENGTH")
        if process_recordings and tail.pos > scene.pos + 1e-9 and tail.pos < scene.rgnend - 1e-9
            and math.abs(tail_end - scene.rgnend) <= 0.2 then
            local body
            for _, candidate in ipairs(targets) do
                if candidate ~= tail and candidate.track == tail.track
                    and math.abs(candidate.pos - scene.pos) <= 0.2 then
                    body = candidate
                    break
                end
            end
            local body_take = body and reaper.GetActiveTake(body.item)
            local tail_take = reaper.GetActiveTake(tail.item)
            local phrase_start = phrase_start_for_recording(tail.pos, tail.scene,
                math.max(1, cfg.switch_wait_bars),
                tail_take and not reaper.TakeIsMIDI(tail_take) and 0.2 or 1e-9)
            -- A short post-wrap stop margin belongs after a completed audio phrase,
            -- not at the start of a new phrase with the whole tail as its pickup.
            local completed_audio_phrase = cfg.record_backfill and cfg.record_end_of_bar
                and body_take and tail_take
                and not reaper.TakeIsMIDI(body_take) and not reaper.TakeIsMIDI(tail_take)
                and reaper.GetMediaItemInfo_Value(body.item, "D_LENGTH") <= 0.2
                and math.abs(tail.scene.rgnend - scene.rgnend) <= 1e-9
                and M.bars_to_time(phrase_start, math.max(1, cfg.switch_wait_bars))
                    <= scene.rgnend + 1e-9
            if body_take and reaper.TakeIsMIDI(body_take) and not cfg.record_lead_in
                and reaper.GetMediaItemInfo_Value(body.item, "D_LENGTH") <= 0.2
                and not has_midi_events(body.item) and has_midi_events(tail.item) then
                skipped_targets[body] = true
                empty_wrap_bodies[#empty_wrap_bodies + 1] = body
                body = nil
            end
            if body then
                if completed_audio_phrase then
                    reaper.SetMediaItemInfo_Value(body.item, "D_POSITION",
                        scene.rgnend + body.pos - scene.pos)
                    local combined = glue_phrase_items({ tail.item, body.item })
                    if not combined then
                        if reaper.ValidatePtr2(0, body.item, "MediaItem*") then
                            reaper.SetMediaItemInfo_Value(body.item, "D_POSITION", body.pos)
                        end
                        error("Scenery: Could not join the recorded audio across the loop boundary.")
                    end
                    tail.item = combined
                    tail.pos = reaper.GetMediaItemInfo_Value(combined, "D_POSITION")
                    skipped_targets[body] = true
                elseif cfg.record_lead_in then
                    local lead_in = reaper.GetMediaItemInfo_Value(tail.item, "D_LENGTH")
                    reaper.SetMediaItemInfo_Value(tail.item, "D_POSITION", scene.pos - lead_in)
                    reaper.SetMediaItemInfo_Value(body.item, "D_POSITION", scene.pos)
                    local combined = glue_phrase_items({ tail.item, body.item })
                    if combined then
                        body.item = combined
                        body.pos = scene.pos - lead_in
                        skipped_targets[tail] = true
                    else
                        reaper.SetMediaItemInfo_Value(tail.item, "D_POSITION", tail.pos)
                        reaper.SetMediaItemInfo_Value(body.item, "D_POSITION", body.pos)
                    end
                else
                    local boundary_notes = midi_notes_crossing_boundary(tail.item, scene.rgnend)
                    apply_midi_boundary_notes(boundary_notes, body.item, scene.pos)
                    reaper.DeleteTrackMediaItem(tail.track, tail.item)
                    skipped_targets[tail] = true
                end
            end
        end
    end
    for _, body in ipairs(empty_wrap_bodies) do
        reaper.DeleteTrackMediaItem(body.track, body.item)
    end

    local process_targets = {}
    for _, target in ipairs(targets) do
        if not skipped_targets[target] then
            process_targets[#process_targets + 1] = target
        end
    end

    local processed = 0
    for _, target in ipairs(process_targets) do
        local track, item, pos = target.track, target.item, target.pos
        local loop_scene = scene
        local scene = target.scene
        local recorded_end = pos + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
        if activate_previous_full_scene_take(item, pos, recorded_end, scene) then
            processed = processed + 1
        elseif cfg.record_auto_loop or cfg.record_backfill or cfg.record_lead_in or cfg.record_lead_out then
            if apply_phrase_recording(track, item, pos, scene, cfg, loop_scene) then
                processed = processed + 1
            end
        else
        -- If the item started before this scene (cross-scene recording) or extended
        -- past the scene boundary (wrap-around), use the scene start as the effective
        -- starting position for bar-snapping, since that's where usable content begins.
        local effective_start_pos = pos
        if pos < scene.pos - 1e-9 or recorded_end > scene.rgnend + 1e-9 then
            effective_start_pos = scene.pos
        end
        local snapped_pos = math.min(scene.rgnend, math.max(scene.pos, M.snap_to_bar(effective_start_pos, "next")))

        -- Trim pre-scene portion if the item started before this scene
        if pos < snapped_pos - 1e-9 then
            local right = reaper.SplitMediaItem(item, snapped_pos)
            if right then
                reaper.DeleteTrackMediaItem(track, item)
                item = right
                -- Ensure the trimmed right piece is positioned at snapped_pos
                reaper.SetMediaItemInfo_Value(item, "D_POSITION", snapped_pos)
                pos = snapped_pos
                recorded_end = snapped_pos + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
            end
        end

        -- a small overshoot past a bar (e.g. from the quantized-stop margin, or
        -- just late-stopping) should trim back to that bar, not pad a whole
        -- extra one on top of it
        local snapped_end = math.min(scene.rgnend, M.snap_to_bar(recorded_end, "next", 0.2))
        if snapped_end <= snapped_pos + 1e-9 then
            snapped_end = math.min(scene.rgnend, M.bars_to_time(snapped_pos, 1))
        end
        local scene_length = scene.rgnend - snapped_pos
        if snapped_end > snapped_pos + 1e-9 and scene_length > 0 then
            if recorded_end > snapped_end + 1e-9 then
                local right = reaper.SplitMediaItem(item, snapped_end)
                if right then reaper.DeleteTrackMediaItem(track, right) end
            end
            -- For MIDI, D_LENGTH/SetMediaItemLength don't touch the take's own
            -- PPQ-based extents (visible in Item Properties), so growing a
            -- short take leaves it reporting its old, un-padded length;
            -- MIDI_SetItemExtents is the API that actually updates that.
            local take = reaper.GetActiveTake(item)
            if take and reaper.TakeIsMIDI(take) then
                local start_qn = reaper.TimeMap2_timeToQN(0, snapped_pos)
                local end_qn = reaper.TimeMap2_timeToQN(0, snapped_end)
                reaper.SetMediaItemInfo_Value(item, "B_LOOPSRC", 0)
                reaper.MIDI_SetItemExtents(item, start_qn, end_qn)
            else
                -- disable loop-source first, else REAPER auto-repeats the take
                -- from its raw recorded end when the item is grown past it -
                -- we want silence there instead, since we tile bars ourselves
                reaper.SetMediaItemInfo_Value(item, "B_LOOPSRC", 0)
                reaper.SetMediaItemLength(item, snapped_end - snapped_pos, true)
            end
            reaper.UpdateItemInProject(item)

            local unit = snapped_end - snapped_pos
            if cfg.record_backfill and snapped_pos > scene.pos + 1e-9 then
                backfill_loop_source(track, item, scene, snapped_pos, snapped_end)
            end

            local dest = snapped_end
            while dest < scene.rgnend - 1e-9 do
                local chunk = linked_chunk(item)
                if not chunk then break end
                local tile = reaper.AddMediaItemToTrack(track)
                reaper.SetItemStateChunk(tile, chunk, false)
                reaper.SetMediaItemInfo_Value(tile, "D_POSITION", dest)
                if dest + unit > scene.rgnend + 1e-9 then
                    local right = reaper.SplitMediaItem(tile, scene.rgnend)
                    if right then reaper.DeleteTrackMediaItem(track, right) end
                end
                dest = dest + unit
            end

            processed = processed + 1
        else
            -- entirely a pickup with no room left in the scene for even a
            -- partial bar (e.g. engine follow() moved the loop mid-record) -
            -- it's noise, not something to leave in the project untouched
            reaper.DeleteTrackMediaItem(track, item)
        end
        end
    end
    return processed
end

linked_chunk = function(item)
    return source_chunk(item, true)
end

-- Copies every item overlapping [src_start, src_end) to the same track,
-- preserving its source-relative offset; ordinary items are clamped to dest_end.
local function apply_audio_fade_in(item, crossfade)
    if not is_audio_item(item) then return end
    local fade_start = crossfade.start
    local fade_end = fade_start + crossfade.length
    local pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
    local item_end = pos + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
    if item_end <= fade_start + 1e-9 or pos >= fade_end - 1e-9 then return end

    if pos < fade_start - 1e-9 then
        item = reaper.SplitMediaItem(item, fade_start)
        if not item then return end
        pos = fade_start
    end

    local fade_in = math.min(fade_end - pos, item_end - pos)
    local existing_fade = reaper.GetMediaItemInfo_Value(item, "D_FADEINLEN")
    if fade_in > existing_fade then
        reaper.SetMediaItemInfo_Value(item, "D_FADEINLEN", fade_in)
    end
end

local function copy_items_with_mode(src_start, src_end, dest_start, dest_end, link_pool, occupied_tracks,
    incoming_crossfades, source_items)
    local offset = dest_start - src_start
    local copied = 0
    for t = 0, reaper.CountTracks(0) - 1 do
        local track = reaper.GetTrack(0, t)
        if not occupied_tracks or not occupied_tracks[track] then
            local candidates = source_items and source_items[track] or {}
            if not source_items then
                for k = 0, reaper.CountTrackMediaItems(track) - 1 do
                    candidates[#candidates + 1] = reaper.GetTrackMediaItem(track, k)
                end
            end
            local sources = {}
            for _, item in ipairs(candidates) do
                local pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION")
                local item_end = pos + reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
                if pos < src_end - 1e-9 and item_end > src_start + 1e-9 then
                    sources[#sources + 1] = { item = item, leadout = leadout_crossfade(item, src_end) }
                end
            end
            for _, source in ipairs(sources) do
                local item = source.item
                local pos = reaper.GetMediaItemInfo_Value(item, "D_POSITION") + offset
                local len = reaper.GetMediaItemInfo_Value(item, "D_LENGTH")
                -- an item whose offset position already lands at/past dest_end has nothing
                -- to keep - SplitMediaItem can't split before an item's own start, so it
                -- would otherwise be copied in full and left overhanging unclamped
                if pos < dest_end - 1e-9 and pos + len > dest_start + 1e-9 then
                    local chunk = source_chunk(item, link_pool)
                    if chunk then
                        local new_item = reaper.AddMediaItemToTrack(track)
                        reaper.SetItemStateChunk(new_item, chunk, false)
                        reaper.SetMediaItemInfo_Value(new_item, "D_POSITION", pos)
                        if pos < dest_start - 1e-9 then
                            local right = reaper.SplitMediaItem(new_item, dest_start)
                            if right then
                                reaper.DeleteTrackMediaItem(track, new_item)
                                new_item = right
                                pos = dest_start
                            else
                                reaper.DeleteTrackMediaItem(track, new_item)
                                new_item = nil
                            end
                        end
                        if new_item then
                            local crossfade = incoming_crossfades and incoming_crossfades[track]
                            if crossfade then apply_audio_fade_in(new_item, crossfade) end
                            local copied_end = pos + reaper.GetMediaItemInfo_Value(new_item, "D_LENGTH")
                            if copied_end > dest_end + 1e-9 and not source.leadout then
                                -- split rather than shrink D_LENGTH: for MIDI takes the source's own
                                -- PPQ extents don't follow D_LENGTH, so notes past dest_end would still show
                                local right = reaper.SplitMediaItem(new_item, dest_end)
                                if right then reaper.DeleteTrackMediaItem(track, right) end
                            end
                            copied = copied + 1
                        end
                    end
                end
            end
        end
    end
    return copied
end

function M.copy_items(src_start, src_end, dest_start, dest_end, occupied_tracks, incoming_crossfades, source_items)
    return copy_items_with_mode(src_start, src_end, dest_start, dest_end, false,
        occupied_tracks, incoming_crossfades, source_items)
end

function M.copy_items_linked(src_start, src_end, dest_start, dest_end, occupied_tracks, incoming_crossfades,
    source_items)
    return copy_items_with_mode(src_start, src_end, dest_start, dest_end, true,
        occupied_tracks, incoming_crossfades, source_items)
end

-- ------------------------------------------------------------------ misc

function M.msg(text)
    reaper.ShowConsoleMsg("[Scenery] " .. tostring(text) .. "\n")
end

return M
