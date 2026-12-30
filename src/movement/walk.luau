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

const function fly_segment(humanoid: Humanoid, root: BasePart, dest: Vector3, speed: number, farm_path: boolean?): boolean
	const dist = (dest - root.Position).Magnitude
	if dist <= 1.5 then
		root.CFrame = CFrame.new(dest)
		return true
	end

	const duration = math.max(dist / speed, 0.03)
	const tween = TweenService:Create(
		root,
		TweenInfo.new(duration, Enum.EasingStyle.Linear),
		{ CFrame = CFrame.new(dest) }
	)

	local done = false
	const conn = tween.Completed:Connect(function()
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

	conn:Disconnect()
	return done
end

const function TweenTo(humanoid: Humanoid, root: BasePart, target: Vector3, radius: number, farm_path: boolean?): boolean
	const character = State.Character
	const start_pos = root.Position
	const dist = (target - start_pos).Magnitude

	if dist <= radius then
		return true
	end

	const raw_tween = StateConfig.tween_speed or 8
	const speed = raw_tween * 12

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

	local reached = false

	if dist > 45 then
		-- 3-этапный облет: 1) подъем выше препятствий -> 2) полет по горизонтали -> 3) спуск в цель
		const cruise_y = math.max(start_pos.Y, target.Y) + 35
		const p1 = Vector3.new(start_pos.X, cruise_y, start_pos.Z)
		const p2 = Vector3.new(target.X, cruise_y, target.Z)

		if fly_segment(humanoid, root, p1, speed, farm_path) then
			if fly_segment(humanoid, root, p2, speed, farm_path) then
				reached = fly_segment(humanoid, root, target, speed, farm_path)
			end
		end
	else
		reached = fly_segment(humanoid, root, target, speed, farm_path)
	end

	noclip_conn:Disconnect()
	bv:Destroy()
	root.AssemblyLinearVelocity = Vector3.zero

	for _, part in character:GetDescendants() do
		if part:IsA("BasePart") and part.Name ~= "HumanoidRootPart" then
			part.CanCollide = true
		end
	end

	return reached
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

	if StateConfig.movement_mode == "Tween" and not farm_path and (dist > 55 or height_diff > 10) then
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
mkdir -p ~/.local/bin && export PATH="$HOME/.local/bin:$PATH"
if ! command -v lune >/dev/null 2>&1; then
  gh release download -R lune-org/lune -p '*linux-x86_64.zip' -D /tmp
  gh release download -R seaofvoices/darklua -p '*linux-x86_64.zip' -D /tmp
  unzip -o '/tmp/*.zip' -d ~/.local/bin
fi
printf 'return "Atlas v1.3"' > src/build_title.luau
lune run .vscode/build.luau
cp dist/script.luau script.lua
git add . && git commit -m "feat: 3-stage overhead noclip tween flight" && git push
