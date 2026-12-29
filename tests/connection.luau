-- Connection owns the listener dispatch protocol. These tests freeze its
-- interface contracts: walk order, varargs, hole skipping, the deferred
-- cleanup window across reentrancy, and the warned error template.

local origRequire = require
local env = getfenv(0) :: any

local warns: { string } = {}
env.warn = function(message: any)
	table.insert(warns, tostring(message))
end

local Connection = origRequire("../src/Core/Connection")

local function makeState(): any
	return {}
end

local function resetWarns()
	table.clear(warns)
end

-- Immediate disconnect removes the slot; repeated disconnects do nothing,
-- and `disconnect` aliases `Disconnect`.
do
	local list: { any } = { "a", "b" }
	local state = makeState()
	local connB = Connection.create(list, "b", state)

	connB:Disconnect()
	assert(list[1] == "a" and #list == 1, "disconnect removed the listed slot")

	connB:Disconnect()
	connB:disconnect()
	assert(#list == 1, "repeated disconnect removed another slot")
end

-- Dispatch walks the list in order and passes varargs through.
do
	local calls: { any } = {}
	local state = makeState()
	Connection.dispatch({
		function(x)
			table.insert(calls, { "first", x })
		end,
		function(x)
			table.insert(calls, { "second", x })
		end,
	}, state, "[Satset] test error: ", "payload")
	assert(calls[1][1] == "first" and calls[1][2] == "payload", "first listener arguments were not passed")
	assert(calls[2][1] == "second" and calls[2][2] == "payload", "second listener arguments were not passed")
	assert(state.dispatchDepth == nil, "depth did not settle at nil after the outermost dispatch")
end

-- Dispatch with no listeners leaves no state behind.
do
	local state = makeState()
	Connection.dispatch({}, state, "[Satset] none error: ")
	assert(state.dispatchDepth == nil, "empty dispatch left depth set")
end

-- A listener disconnecting itself while running: the rest of the walk
-- continues, and the slot disappears once the dispatch returns.
do
	local list: { any } = {}
	local state = makeState()
	local order: { string } = {}

	local connA: any
	local function first()
		table.insert(order, "first")
		connA:Disconnect()
	end
	local function second()
		table.insert(order, "second")
	end
	table.insert(list, first)
	table.insert(list, second)
	connA = Connection.create(list, first, state)

	Connection.dispatch(list, state, "[Satset] t error: ")
	assert(order[1] == "first" and order[2] == "second", "listeners after a self-disconnect still ran")
	assert(#list == 1 and list[1] == second, "self-disconnected slot was not removed at the dispatch exit")
end

-- A listener disconnecting a later slot: the later one is skipped in the
-- same walk and removed at the exit.
do
	local list: { any } = {}
	local state = makeState()
	local order: { string } = {}

	local connB: any
	local function first()
		table.insert(order, "first")
		connB:Disconnect()
	end
	local function second()
		table.insert(order, "second")
	end
	table.insert(list, first)
	table.insert(list, second)
	connB = Connection.create(list, second, state)

	Connection.dispatch(list, state, "[Satset] t error: ")
	assert(order[1] == "first" and #order == 1, "a later-disconnected listener still ran")
	assert(#list == 1, "the late-disconnected slot was not removed at the dispatch exit")
end

-- Errors in one listener warn through the passed prefix and never stop the
-- walk.
do
	local list: { any } = {}
	local state = makeState()
	local ran = 0
	resetWarns()

	local function broken()
		error("boom")
	end
	local function healthy()
		ran += 1
	end
	table.insert(list, broken)
	table.insert(list, healthy)

	Connection.dispatch(list, state, "[Satset] Packet 'Gold' listener error: ")
	assert(ran == 1, "the healthy listener did not run after a failing one")
	assert(state.dispatchDepth == nil, "an erroring listener broke the dispatch state")
	assert(
		#warns == 1 and warns[1]:find("[Satset] Packet 'Gold' listener error: ", 1, true) == 1,
		"the warned message lost the surface prefix"
	)
	assert(warns[1]:find("boom", 1, true) ~= nil, "the warned message lost the error text")
end

-- Reentrant dispatch: a slot marked during the nested walk survives until
-- the outermost walk returns, and its false marker is skipped everywhere.
do
	local list: { any } = {}
	local state = makeState()
	local order: { string } = {}
	local reentrancyDone = false

	local targetC: any
	local function targetA()
		table.insert(order, "A")
		if not reentrancyDone then
			reentrancyDone = true
			table.insert(list, targetC)
			local connC = Connection.create(list, targetC, state)
			connC:Disconnect()

			Connection.dispatch(list, state, "[Satset] t error: ")
			assert(#list == 3 and list[3] == false, "the deferred slot was removed while the outer walk was still open")
		end
	end
	local function targetB()
		table.insert(order, "B")
	end

	table.insert(list, targetA)
	table.insert(list, targetB)
	targetC = function()
		table.insert(order, "C")
	end

	Connection.dispatch(list, state, "[Satset] t error: ")
	assert(
		order[1] == "A" and order[2] == "A" and order[3] == "B" and order[4] == "B",
		"the reentrant walk ran in the wrong order"
	)
	assert(
		#list == 2 and list[1] == targetA and list[2] == targetB,
		"the deferred slot was not cleaned at the outermost exit"
	)
	assert(state.dispatchDepth == nil and state.pendingCleanup == false, "state fields did not settle after reentrancy")
end

-- Connection.dispatch2 matches dispatch contracts for the fixed 2-arg path
do
	local calls: { any } = {}
	local state = makeState()
	Connection.dispatch2({
		function(a, b)
			table.insert(calls, { "only", a, b })
		end,
	}, state, "[Satset] d2 error: ", "data", "sender")
	assert(
		#calls == 1 and calls[1][1] == "only" and calls[1][2] == "data" and calls[1][3] == "sender",
		"dispatch2 single listener args mismatch"
	)
	assert(state.dispatchDepth == nil, "dispatch2 single listener left depth set")

	Connection.dispatch2({}, state, "[Satset] d2 empty: ", "data", "sender")
	assert(state.dispatchDepth == nil, "dispatch2 empty left depth set")

	local list: { any } = {}
	local order: { string } = {}
	local connA: any
	local connB: any
	local function first(a, b)
		assert(a == 1 and b == 2, "dispatch2 multi listener args mismatch")
		table.insert(order, "A")
		connA:Disconnect()
		connB:Disconnect()
	end
	local function second()
		table.insert(order, "B")
	end
	local function third()
		table.insert(order, "C")
	end
	table.insert(list, first)
	table.insert(list, second)
	table.insert(list, third)
	connA = Connection.create(list, first, state)
	connB = Connection.create(list, second, state)
	Connection.dispatch2(list, state, "[Satset] d2 error: ", 1, 2)
	assert(#order == 2 and order[1] == "A" and order[2] == "C", "dispatch2 disconnect order mismatch")
	assert(#list == 1 and list[1] == third, "dispatch2 deferred cleanup failed")

	resetWarns()
	local ran = 0
	Connection.dispatch2({
		function()
			error("d2-boom")
		end,
		function()
			ran += 1
		end,
	}, state, "[Satset] Packet 'Silver' listener error: ", "p", "s")
	assert(ran == 1, "dispatch2 healthy listener did not run after error")
	assert(state.dispatchDepth == nil, "dispatch2 error left depth set")
	assert(
		#warns == 1
			and warns[1]:find("[Satset] Packet 'Silver' listener error: ", 1, true) == 1
			and warns[1]:find("d2-boom", 1, true) ~= nil,
		"dispatch2 error warn format mismatch"
	)

	local rList: { any } = {}
	local rOrder: { string } = {}
	local nested = false
	local rC: any
	local function rA()
		table.insert(rOrder, "A")
		if not nested then
			nested = true
			table.insert(rList, rC)
			local cC = Connection.create(rList, rC, state)
			cC:Disconnect()
			Connection.dispatch2(rList, state, "[Satset] d2 re: ", "x", "y")
			assert(#rList == 3 and rList[3] == false, "dispatch2 deferred slot removed inside nested call")
		end
	end
	local function rB()
		table.insert(rOrder, "B")
	end
	rC = function()
		table.insert(rOrder, "C")
	end
	table.insert(rList, rA)
	table.insert(rList, rB)
	Connection.dispatch2(rList, state, "[Satset] d2 re: ", "x", "y")
	assert(
		#rOrder == 4 and rOrder[1] == "A" and rOrder[2] == "A" and rOrder[3] == "B" and rOrder[4] == "B",
		"dispatch2 reentrant order mismatch"
	)
	assert(#rList == 2 and state.dispatchDepth == nil and state.pendingCleanup == false, "dispatch2 reentrant cleanup")
end

print("connection dispatch tests passed")
