cat << 'EOF' > src/movement/walk.luau
const State = require("@s/state")
const Context = State.Context
const StateConfig = require("@s/core/config").State

const Services = require("@s/services")
const UserInputService = Services.UserInputService
const TweenService = Services.TweenService
const Heartbeat = Services.RunService.Heartbeat
const PreRender = Services.RunService.PreRender
const Stepped = Services.RunService.Stepped

const function InAir(character: Model, humanoid: Humanoid): boolean
	if humanoid.Jump then
		return true
	end

	const state = humanoid:GetState()
	return state == Enum.HumanoidStateType.Freefall
		or state == Enum.HumanoidStateType.Landed
		or character:FindFirstChild("Glider") ~= nil
end

const function HorizontalDistanceSquared(from: Vector3, to: Vector3): number
	const dx, dz = to.X - from.X, to.Z - from.Z
	return dx * dx + dz * dz
end

const function Stopped(humanoid: Humanoid): boolean
	return humanoid.Health == 0 or Context.Cancelled == true or StateConfig.stop_everything == true
end

const function get_target_walkspeed(): number
	const min_ws = StateConfig.min_walkspeed or 50
	const max_ws = StateConfig.max_walkspeed or 90

	if not StateConfig.smart_walkspeed then
		return min_ws
	end

	if StateConfig.max_speed_outside and not State.Field then
		return max_ws
	end

	if Context.Priority and Context.Priority >= 10 then
		return max_ws
	end

	return math.clamp(max_ws, min_ws, max_ws)
end

const function apply_walkspeed(humanoid: Humanoid)
	if StateConfig.enable_walkspeed then
		humanoid.WalkSpeed = get_target_walkspeed()
	end
end

const function Jump()
	const disabled: { ConnectionGarbage? } = {}
	for _, v in getconnections(UserInputService.JumpRequest) do
		table.insert(disabled, v)
		v:Disable()
	end

	-- stylua: ignore start
	State.Humanoid.Jump = true
	for _, v in disabled do v:Enable() end
end

const function WaitUntilLanded(character: Model, humanoid: Humanoid): boolean
	const end_time = os.clock() + 4

	while not Stopped(humanoid) and os.clock() < end_time do
		if not InAir(character, humanoid) then
			return true
		end

		Heartbeat:Wait()
	end

	return false
end

const function TweenTo(humanoid: Humanoid, root: BasePart, target: Vector3, radius: number, farm_path: boolean?): boolean
	const character = State.Character
	const dist = (target - root.Position).Magnitude

	if dist <= radius then
		return true
	end

	const raw_tween = StateConfig.tween_speed or 8
	const speed = raw_tween * 12
	const duration = math.max(dist / speed, 0.05)

	const bv = Instance.new("BodyVelocity")
	bv.Name = "AtlasTweenHold"
	bv.MaxForce = Vector3.new(1e5, 1e5, 1e5)
	bv.Velocity = Vector3.zero
	bv.Parent = root

	const noclip_conn = Stepped:Connect(function()
		for _, part in character:GetDescendants() do
			if part:IsA("BasePart") then
				part.CanCollide = false
			end
		end
	end)

	const tween = TweenService:Create(
		root,
		TweenInfo.new(duration, Enum.EasingStyle.Linear),
		{ CFrame = CFrame.new(target) }
	)

	local done = false
	const completed_conn = tween.Completed:Connect(function()
		done = true
	end)

	tween:Play()

	while not done and not Stopped(humanoid) and not (farm_path and Context.Cancelled2) do
		root.AssemblyLinearVelocity = Vector3.zero
		Heartbeat:Wait()
	end

	if not done then
		tween:Cancel()
	end

	completed_conn:Disconnect()
	noclip_conn:Disconnect()
	bv:Destroy()
	root.AssemblyLinearVelocity = Vector3.zero

	for _, part in character:GetDescendants() do
		if part:IsA("BasePart") and part.Name ~= "HumanoidRootPart" then
			part.CanCollide = true
		end
	end

	return done
end

const function MoveTowardFor(humanoid: Humanoid, root: BasePart, target: Vector3, duration: number): boolean
	const x, z = target.X, target.Z

	while not Stopped(humanoid) do
		apply_walkspeed(humanoid)

		const pos = root.Position
		const dx, dz = x - pos.X, z - pos.Z

		if dx * dx + dz * dz < 16 or duration <= 0 then
			return true
		end

		humanoid:Move(Vector3.new(dx, 0, dz).Unit, false)
		duration -= PreRender:Wait()
	end

	return false
end

const STUCK_FRAMES = 6

const function WalkTo(
	humanoid: Humanoid,
	root: BasePart,
	target: Vector3,
	radius: number,
	spatial: boolean?,
	next_target: Vector3?,
	route_start_y: number?,
	farm_path: boolean?
): boolean
	const dist = (target - root.Position).Magnitude
	const height_diff = math.abs(target.Y - root.Position.Y)

	if StateConfig.movement_mode == "Tween" and not farm_path and (dist > 60 or height_diff > 10) then
		return TweenTo(humanoid, root, target, radius, farm_path)
	end

	const limit = radius * radius
	const bounded = not route_start_y and not farm_path
	const x, y, z = target.X, target.Y, target.Z
	local elapsed, stuck, stuck_frames = 0, 0, 0
	local last = root.Position
	local pos = last

	while not Stopped(humanoid) and not (farm_path and Context.Cancelled2) do
		apply_walkspeed(humanoid)

		const dx, dz = x - pos.X, z - pos.Z
		const dy = if spatial then y - pos.Y else 0
		const horizontal = dx * dx + dz * dz

		if horizontal + dy * dy < limit then
			return true
		end

		if next_target and route_start_y and route_start_y > pos.Y + 2 then
			if horizontal > HorizontalDistanceSquared(pos, next_target) then
				return true
			end
		end

		if (bounded and elapsed >= 6) or (stuck > 0.1 and stuck_frames >= STUCK_FRAMES) or horizontal == 0 then
			break
		end

		humanoid:Move(Vector3.new(dx, 0, dz).Unit, false)
		const dt = PreRender:Wait()
		elapsed += dt

		pos = root.Position
		if elapsed > 0.2 and (pos - last).Magnitude < 0.1 then
			stuck += dt
			stuck_frames += 1

			if not bounded and stuck > 0.1 and stuck_frames >= STUCK_FRAMES then
				break
			end
		else
			last = pos
			stuck, stuck_frames = 0, 0
		end
	end

	return false
end

const function WalkRoute(
	humanoid: Humanoid,
	root: BasePart,
	target: Vector3,
	next_target: Vector3?,
	route_start_y: number
): boolean
	if StateConfig.movement_mode == "Tween" then
		return TweenTo(humanoid, root, target, 4, false)
	end

	local reached = WalkTo(humanoid, root, target, 4, false, next_target, route_start_y)
	local misses = 0

	for _ = 1, 12 do
		const y = root.Position.Y
		if reached or misses >= 3 or Stopped(humanoid) or target.Y < y + 3 then
			break
		end

		Jump()
		reached = WalkTo(humanoid, root, target, 4, false, next_target, route_start_y)
		misses = if root.Position.Y > y + 1 then 0 else misses + 1
	end

	return reached
end

return {
	InAir = InAir,
	HorizontalDistanceSquared = HorizontalDistanceSquared,
	Stopped = Stopped,
	Jump = Jump,
	WaitUntilLanded = WaitUntilLanded,

	TweenTo = TweenTo,
	MoveTowardFor = MoveTowardFor,
	WalkTo = WalkTo,
	WalkRoute = WalkRoute,
}
EOF
cat << 'EOF' > src/movement/init.luau
const Types = require("@s/types")
const Items = require("@s/listeners/state").Items

const State = require("@s/state")
const Context = State.Context
const StateConfig = require("@s/core/config").State

const Services = require("@s/services")
const RunService = Services.RunService
const Player = Services.LocalPlayer
const WaitWhile = Services.WaitWhile

const Remotes = require("@s/remotes")
const Shops = require("@s/movement/shops")

const Pathfind = require("@s/movement/pathfinding").Pathfind
const Walk = require("@s/movement/walk")
const Stopped = Walk.Stopped

const MenuTask = require("@s/tasks/main/2.menus")
const DoDialog = MenuTask.DoDialog
const Dialog = MenuTask.Dialog

const CAVE_RANGE = 500
const JUMP_POS = Vector3.new(-2, 0, 8)

const params = RaycastParams.new()
params.IncludeInstances = { workspace.Cave }

local GummyLeave: () -> boolean
local MoveToGlueDispenser: (Vector3) -> boolean

const function Move(waypoint: Vector3, name: string?, waypoints: { Types.Waypoint }?, skip_cave_exit: boolean?): boolean
	if name == "Glue Dispenser" or name == "Gummy Mask" or name == "Gummyballer" then
		return MoveToGlueDispenser(waypoint)
	end

	if not skip_cave_exit and (State.Root.Position - waypoint).Magnitude > 9 and not GummyLeave() then
		return false
	end

	const root = State.Root
	if (root.Position - waypoint).Magnitude > 9 then
		if StateConfig.movement_mode == "Tween" then
			return Walk.TweenTo(State.Humanoid, root, waypoint + Vector3.new(0, 3, 0), 6, false)
		end

		if not Pathfind(waypoint, name, waypoints) then
			return false
		end

		WaitWhile(function()
			return root.AssemblyLinearVelocity.Magnitude > 0.1
		end, 2)

		if (root.Position - waypoint).Magnitude > 9 then
			return false
		end
	end
	return true
end

MoveToGlueDispenser = function(waypoint: Vector3): boolean
	const character = State.Character
	const humanoid = State.Humanoid
	const root = State.Root

	if (root.Position - waypoint).Magnitude > CAVE_RANGE then
		const claimer = workspace.Toys:FindFirstChild("Gummy Bee Claimer")
		const platform = if claimer then claimer:FindFirstChild("Platform") else nil

		if
			not platform
			or not platform:IsA("BasePart")
			or not Move(platform.Position + JUMP_POS, "Gummy Bee Claimer", nil, true)
		then
			return false
		end

		const now = workspace:GetServerTimeNow()
		const last = Remotes.Cache().PlayerActiveTimes.Gumdrops
		local cooldown = if type(last) == "number" then math.clamp(2 - (now - last), 0, 2) else 0

		while cooldown > 0 and not Stopped(humanoid) do
			cooldown -= RunService.Heartbeat:Wait()
		end

		if not Walk.WaitUntilLanded(character, humanoid) then
			return false
		end

		Walk.Jump()
		const end_time = os.clock() + 4

		while not Items.GummyBee and os.clock() < end_time and RunService.Heartbeat:Wait() do
			if Stopped(humanoid) then
				return false
			end
		end

		Remotes.Event.PlayerActivesCommand({
			Name = "Gumdrops",
		})

		if
			not WaitWhile(function()
				return not Stopped(humanoid) and (root.Position - waypoint).Magnitude > CAVE_RANGE
			end, 4) or Stopped(humanoid)
		then
			return false
		end

		if not Walk.WaitUntilLanded(character, humanoid) then
			return false
		end
	end

	return Walk.WalkTo(humanoid, root, waypoint, 8, true)
end

GummyLeave = function(): boolean
	if (State.Root.Position - Shops.GummyBearShop).Magnitude >= CAVE_RANGE then
		return true
	end

	if table.find(Remotes.Cache().Accessories, "Gummy Mask") then
		const npc = workspace.NPCs["Gummy Bear"]
		if not Move(npc.Platform.Position, "Gummy Bear", nil, true) then
			return false
		end

		-- stylua: ignore start
		Remotes.Button("NPCs", nil, Player, npc)
		const visible = WaitWhile(function() return not Dialog.Visible end, 4)
		-- stylua: ignore end

		if not visible then
			return false
		end

		const root = State.Root
		const ok = DoDialog()

		if not ok then
			return false
		end

		if
			not WaitWhile(function()
				return (root.Position - npc.Platform.Position).Magnitude < CAVE_RANGE
			end, 4)
		then
			return false
		end
	else
		State.Humanoid.Health = 0
		Player.CharacterAdded:Wait()
		task.wait(1)
	end

	return not Context.Cancelled
end

const CLOUD_BOOSTS = {
	"Cloud Boost",
	"Cloud Boost+",
}

const function FarmParticle<K, V>(
	target: Vector3 | BasePart,
	range: number,
	bucket: ({ [K]: V? } | Types.TokenBucket)?,
	id: K?,
	remove: boolean?,
	collect: boolean?,
	moving: boolean?,
	cloud: boolean?
): boolean
	const root = State.Root
	const humanoid = State.Humanoid

	const range_sq = range * range
	const start = os.clock()

	local last, walking = root.Position, nil
	local stuck = 0

	while true do
		if Context.Cancelled or Context.Cancelled2 or bucket and id and not bucket[id] then
			return false
		end

		const player_pos = root.Position
		const pos = if moving then target.Position else target

		const dx = pos.X - player_pos.X
		const dz = pos.Z - player_pos.Z
		const distance = dx * dx + dz * dz

		if distance < range_sq then
			if cloud then
				const now = workspace:GetServerTimeNow()
				for _, v in CLOUD_BOOSTS do
					const started = Remotes.GetBuffInfo(v)
					if started and now - started < 1 then
						cloud = nil
						break
					end
				end

				if not (walking and distance > 9) then
					walking = nil
					RunService.Heartbeat:Wait()
					continue
				end
			else
				if collect and id then
					Items.PreciseCollected[id] = true
				elseif remove and bucket and id then
					bucket[id] = nil
				end

				return true
			end
		end

		walking = true
		humanoid:Move(Vector3.new(dx, 0, dz).Unit, false)
		const dt = RunService.PreRender:Wait()

		if os.clock() - start > 0.2 and (root.Position - last).Magnitude < 0.1 then
			stuck += dt
			if stuck > 0.1 then
				return false
			end
		else
			last = root.Position
			stuck = 0
		end
	end
end

return {
	Move = Move,
	GummyLeave = GummyLeave,
	FarmParticle = FarmParticle,
}
EOF
mkdir -p ~/.local/bin && export PATH="$HOME/.local/bin:$PATH"
if ! command -v lune >/dev/null 2>&1; then
  gh release download -R lune-org/lune -p '*linux-x86_64.zip' -D /tmp
  gh release download -R seaofvoices/darklua -p '*linux-x86_64.zip' -D /tmp
  unzip -o '/tmp/*.zip' -d ~/.local/bin
fi
printf 'return "Atlas v1.3"' > src/build_title.luau
lune run .vscode/build.luau
cp dist/script.luau script.lua
git add . && git commit -m "fix: smooth TweenService noclip flight between fields and fast field walk" && git push
