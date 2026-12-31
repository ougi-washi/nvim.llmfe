if vim.g.loaded_ai_fe then return end
vim.g.loaded_ai_fe = true
if vim.fn.exists(':AI') ~= 2 then require('ai_fe').setup() end
