-- Restore Settings-managed keyboard layouts after input.lua applies defaults.

local M = {}

local function trim(value)
    return (value:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function read(path)
    local file = io.open(path, "r")
    if not file then return nil end

    local options, blocks = {}, {}
    for raw in file:lines() do
        local line = trim(raw:gsub("#.*$", ""))
        local block = line:match("^(.-)%s*{$")
        if block then
            blocks[#blocks + 1] = trim(block)
        elseif line == "}" then
            blocks[#blocks] = nil
        else
            local key, value = line:match("^([^=]+)=(.*)$")
            if key and #blocks == 1 and blocks[1] == "input" then
                key, value = trim(key), trim(value)
                if key == "kb_layout" or key == "kb_variant" or key == "kb_options" then
                    options[key] = value
                end
            end
        end
    end
    file:close()
    return options
end

local function layout_list(value, allow_empty)
    if not value or (value == "" and not allow_empty) then return nil end
    for item in value:gmatch("[^,]*") do
        if item == "" then
            if not allow_empty then return nil end
        elseif not item:match("^[-_%w]+$") and item ~= "" then
            return nil
        end
    end
    return value
end

local function option_list(value)
    if not value then return nil end
    if value == "" then return value end
    for item in value:gmatch("[^,]+") do
        if not item:match("^[-_%w:]+$") then return nil end
    end
    return value
end

function M.load(path)
    local options = read(path)
    if not options then return end

    local layouts = layout_list(options.kb_layout, false)
    local variants = layout_list(options.kb_variant, true)
    local xkb_options = option_list(options.kb_options)
    if not layouts or not variants or not xkb_options then
        print("keyboard_loader: " .. path .. ": invalid keyboard options; skipped")
        return
    end

    local applied, err = pcall(hl.config, {
        input = {
            kb_layout = layouts,
            kb_variant = variants,
            kb_options = xkb_options,
        },
    })
    if not applied then
        print("keyboard_loader: " .. path .. ": " .. tostring(err))
    end
end

return M
