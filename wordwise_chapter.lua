--[[--
wordwise_chapter.lua — chapter boundary helpers for AI pre-translation.

Pure functions only: given a document's TOC and a page, work out the page range
of the chapter that page belongs to. Keeping this logic in its own module makes
it unit-testable without a live crengine document.

KOReader page numbers are 1-based. A TOC entry is a table with at least:
  page      (number, 1-based) — the page the heading starts on
  depth     (number)          — heading nesting level
  title     (string)          — heading text
  xpointer  (string)          — DOM position of the heading
The chapter that contains `page` runs from that heading's page up to the page
before the NEXT heading, clamped to the document's page count.
--]]--

local M = {}

-- Return the [start_page, end_page] range (1-based, inclusive) of the chapter
-- containing `page`, plus the 1-based TOC index and heading title.
-- Returns nil when there is no usable TOC (e.g. a TXT with no headings), in
-- which case the caller should fall back to the normal per-page path.
function M.boundsForPage(toc, page, page_count)
    if type(toc) ~= "table" or #toc == 0 then return nil end
    if type(page) ~= "number" then return nil end
    if type(page_count) ~= "number" or page_count < 1 then page_count = page end

    -- Find the last TOC entry whose page is <= the current page. Entries with
    -- a missing/invalid page are ignored. TOC entries are expected sorted by
    -- page, but we scan all of them to be safe.
    local idx = nil
    for i, item in ipairs(toc) do
        local p = type(item) == "table" and tonumber(item.page) or nil
        if p then
            if p <= page then
                idx = i
            else
                break
            end
        end
    end
    if not idx then return nil end

    local start_page = tonumber(toc[idx].page)
    if not start_page then return nil end
    if start_page < 1 then start_page = 1 end

    -- End = page before the next heading (any depth) that starts after start.
    local end_page = page_count
    for j = idx + 1, #toc do
        local p = type(toc[j]) == "table" and tonumber(toc[j].page) or nil
        if p and p > start_page then
            end_page = p - 1
            break
        end
    end
    if end_page < start_page then end_page = start_page end
    if end_page > page_count then end_page = page_count end

    local title = type(toc[idx].title) == "string" and toc[idx].title or ""
    return start_page, end_page, idx, title
end

-- A stable key for de-duplicating chapter prefetch triggers.
function M.chapterKey(start_page, end_page)
    return tostring(start_page) .. "-" .. tostring(end_page)
end

return M
