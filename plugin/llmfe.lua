if vim.g.loaded_llmfe then return end
vim.g.loaded_llmfe = true
if vim.fn.exists(':Llfme') ~= 2 then require('llmfe').setup() end
