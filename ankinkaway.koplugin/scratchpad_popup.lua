local pen_in_range = false
local pen_last_seen = 0
local PEN_PALM_GRACE_SEC = 0.6 -- keep palm rejected briefly after pen lifts out of hover
local PALM_TOUCH_MAJOR_THRESHOLD = 200 -- tune with evtest on your Scribe if needed
local mt_slot_is_palm = {}
local cur_mt_slot = 0

local function dropNonPenSlots(inp)
    if not inp or not inp.ev_slots then return end
    for slot_idx, slot in pairs(inp.ev_slots) do
        if slot_idx ~= inp.pen_slot and slot.id and slot.id ~= -1 then
            inp:setMtSlot(slot_idx, "id", -1)
        end
    end
end

local function installScribeInputHook()
    if hook_installed or not Device.input or not Device.input.registerEventAdjustHook then
        return
    end
    hook_installed = true
    if Device.touch_dev and Device.input.opened_devices and Device.input.opened_devices[Device.touch_dev] then
        mt_fds[Device.input.opened_devices[Device.touch_dev]] = true
    end
    Device.input:registerEventAdjustHook(function(inp, ev)
        if not active_scratchpad then return end
        local fd = ev.fd

        -- Classify fd even if pen was already hovering/down when popup opened
        if fd then
            if ev.type == C.EV_ABS and (
                ev.code == C.ABS_MT_SLOT
                or ev.code == C.ABS_MT_TRACKING_ID
                or ev.code == C.ABS_MT_POSITION_X
                or ev.code == C.ABS_MT_POSITION_Y
                or ev.code == C.ABS_MT_TOUCH_MAJOR
                or ev.code == C.ABS_MT_TOOL_TYPE
            ) then
                mt_fds[fd] = true
                pen_fds[fd] = nil
            elseif (ev.type == C.EV_KEY and (
                ev.code == C.BTN_TOOL_PEN or ev.code == C.BTN_TOOL_RUBBER
                or ev.code == C.BTN_STYLUS or ev.code == C.BTN_STYLUS2
            )) or (ev.type == C.EV_ABS and (ev.code == C.ABS_DISTANCE or ev.code == C.ABS_X or ev.code == C.ABS_Y)) then
                if not mt_fds[fd] then
                    pen_fds[fd] = true
                end
            end
        end

        -- Track pen proximity & keep Wacom locked to pen_slot
        if fd and pen_fds[fd] then
            if ev.type == C.EV_KEY and (ev.code == C.BTN_TOOL_PEN or ev.code == C.BTN_TOOL_RUBBER) then
                pen_in_range = (ev.value == 1)
                pen_last_seen = os.clock()
                if pen_in_range then
                    dropNonPenSlots(inp)
                end
            elseif (ev.type == C.EV_ABS and (ev.code == C.ABS_X or ev.code == C.ABS_Y or ev.code == C.ABS_PRESSURE or ev.code == C.ABS_DISTANCE))
                or (ev.type == C.EV_KEY and ev.code == C.BTN_TOUCH) then
                pen_in_range = true
                pen_last_seen = os.clock()
                if inp.setupSlotData and inp.pen_slot then
                    inp:setupSlotData(inp.pen_slot)
                end
            end
            return
        end

        -- Reject palm / non-pen touch from pt_mt
        if fd and mt_fds[fd] then
            if ev.type == C.EV_ABS then
                if ev.code == C.ABS_MT_SLOT then
                    cur_mt_slot = ev.value
                elseif ev.code == C.ABS_MT_TRACKING_ID and ev.value == -1 then
                    mt_slot_is_palm[cur_mt_slot] = nil
                elseif ev.code == C.ABS_MT_TOOL_TYPE and ev.value >= 2 then -- MT_TOOL_PALM
                    mt_slot_is_palm[cur_mt_slot] = true
                elseif ev.code == C.ABS_MT_TOUCH_MAJOR and ev.value >= PALM_TOUCH_MAJOR_THRESHOLD then
                    mt_slot_is_palm[cur_mt_slot] = true
                end
            end

            local pen_recent = pen_in_range or ((os.clock() - pen_last_seen) < PEN_PALM_GRACE_SEC)
            local canvas = active_scratchpad.canvas
            local touch_disabled = canvas and (not canvas.allow_touch)

            if pen_recent or mt_slot_is_palm[cur_mt_slot] or touch_disabled then
                -- Never drop EV_SYN, or the input frame won't flush; drop the MT/ABS/KEY payload and clear any active slot
                if ev.type ~= C.EV_SYN then
                    if not (ev.type == C.EV_ABS and ev.code == C.ABS_MT_TRACKING_ID and ev.value == -1) then
                        dropNonPenSlots(inp)
                        ev.type = 0xFF
                        return
                    end
                end
            end
        end
    end)
end
