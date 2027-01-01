return {
	ApplyBatch = function(replica, batch)
		local entities = replica.Data.entities
		for i = 1, #batch do
			local delta = batch[i]
			local id = delta.i
			local st = entities[id]
			if st == nil then
				entities[id] = { position = delta.p, health = delta.h, flags = delta.f }
			else
				if delta.p ~= nil then
					st.position = delta.p
				end
				if delta.h ~= nil then
					st.health = delta.h
				end
				if delta.f ~= nil then
					st.flags = delta.f
				end
			end
		end
	end,
}
