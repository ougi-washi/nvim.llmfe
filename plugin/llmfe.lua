if vim.g.loaded_llmfe then return end
vim.g.loaded_llmfe = true
if vim.fn.exists(':LLMFE') ~= 2 then require('llmfe').setup() end
