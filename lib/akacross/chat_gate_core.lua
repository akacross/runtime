-- SPDX-License-Identifier: GPL-3.0-or-later
--[[
    akacross.chat_gate_core - what the chat gate does to one server line.

    A script returning false (or a rewritten table) from onServerMessage
    changes the line for every script after it too. So mods mark lines here
    instead, the line travels on untouched, and the gate applies the marks.
    A mark names its line by colour and text as received; every line the
    gate sees settles all pending marks, so a mark never outlives its line.

    Pure logic: no natives, no events. chat_gate.lua is the script around it.
]]
local M = {_VERSION = '0.1.2'}

-- A runaway producer must not grow the list without bound inside one line.
M.MAX_PENDING = 64

function M.new()
    local gate = {pending = {}, stats = {marks = 0, lines = 0, hidden = 0, replaced = 0, stale = 0}}

    --- Hide this line from the client. The scripts after the caller still see it.
    function gate:hide(color, text)
        if type(color) ~= 'number' or type(text) ~= 'string' then return false end
        if #self.pending >= M.MAX_PENDING then return false end
        self.pending[#self.pending + 1] = {color = color, text = text}
        self.stats.marks = self.stats.marks + 1
        return true
    end

    --- Show the client newColor/newText in this line's place; others see the original.
    function gate:replace(color, text, newColor, newText)
        if type(color) ~= 'number' or type(text) ~= 'string'
            or type(newColor) ~= 'number' or type(newText) ~= 'string' then return false end
        if #self.pending >= M.MAX_PENDING then return false end
        self.pending[#self.pending + 1] = {color = color, text = text,
            newColor = newColor, newText = newText}
        self.stats.marks = self.stats.marks + 1
        return true
    end

    -- settle(color, text) -> 'drop' | newColor, newText | nil, per line. A hide
    -- wins over a replace; between replaces the last mark (the later script)
    -- wins.
    function gate:settle(color, text)
        local drop, newColor, newText = false, nil, nil
        self.stats.lines = self.stats.lines + 1
        for _, mark in ipairs(self.pending) do
            if mark.color == color and mark.text == text then
                if mark.newText then
                    newColor, newText = mark.newColor, mark.newText
                else
                    drop = true
                end
            else
                self.stats.stale = self.stats.stale + 1
                -- Diagnostics (/chatgate): the mark, and the line it met.
                self.lastMiss = {markColor = mark.color, markText = mark.text,
                    lineColor = color, lineText = text}
            end
        end
        self.pending = {}
        if drop then
            self.stats.hidden = self.stats.hidden + 1
            return 'drop'
        end
        if newText then
            self.stats.replaced = self.stats.replaced + 1
            return newColor, newText
        end
        return nil
    end

    return gate
end

return M
