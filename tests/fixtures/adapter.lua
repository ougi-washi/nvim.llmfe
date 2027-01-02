return function(adapter, name)
  name = name or 'model'
  require('llmfe').register(name, adapter)
  require('llmfe.model').load = function() return { provider = name } end
end
