-- Executed in the connected editor by luaeval. Only _A contains user data.
-- Restrict access to normal, named buffers visible in this Neovim session.
local api = vim.api
local req = vim.json.decode((_A:gsub("..", function(h) return string.char(tonumber(h,16)) end)))
local function response(data) return vim.json.encode(data) end
local function deny(reason) return response({error=reason}) end
local visible, buffers = {}, {}
for _,win in ipairs(api.nvim_list_wins()) do
  local b = api.nvim_win_get_buf(win)
  local path = api.nvim_buf_get_name(b)
  if not visible[b] and #path > 0 and vim.bo[b].buftype == "" and vim.fn.isdirectory(path) == 0 then
    visible[b] = true
    if #buffers < 64 then
      table.insert(buffers, {buffer=b,file=vim.fn.fnamemodify(path,":t"),revision=api.nvim_buf_get_changedtick(b),modified=vim.bo[b].modified})
    end
  end
end
if req.action == "list" then return response({buffers=buffers}) end
local b = req.buffer
if not visible[b] then return deny("Open the file in a visible editor window first.") end
local rev = api.nvim_buf_get_changedtick(b)
local size = api.nvim_buf_line_count(b)
local pos = req.first - 1
if req.action == "read" then
  if pos >= size then return deny("Line outside the buffer.") end
  local text = table.concat(api.nvim_buf_get_lines(b,pos,math.min(pos+req.count,size),true),"\n")
  if #text > 32768 then return deny("Read fewer lines.") end
  return response({buffer=b,revision=rev,lines=size,text=text,modified=vim.bo[b].modified})
end
if req.action ~= "replace" or req.revision ~= rev then return deny("Read the current revision before editing.") end
if not vim.bo[b].modifiable or vim.bo[b].readonly then return deny("Read-only buffer.") end
if pos+req.count > size then return deny("Edit outside the buffer.") end
local lines = req.text == "" and {} or vim.split(req.text,"\n",{plain=true})
api.nvim_buf_set_lines(b,pos,pos+req.count,true,lines)
return response({buffer=b,revision=api.nvim_buf_get_changedtick(b),modified=vim.bo[b].modified,review="Review in Neovim and save with :w."})
