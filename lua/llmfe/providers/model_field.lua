return function(value)
  if type(value) ~= 'string' or value == '' or value:find('%c') then return nil end
  if require('llmfe.project').sensitive(value) then return nil end
  return value
end
