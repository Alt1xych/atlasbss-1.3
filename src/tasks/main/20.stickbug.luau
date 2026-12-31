const Types = require("@s/types")
const Manager = require("@s/core/manager")
const State = require("@s/state")
const Context = State.Context

const Config = require("@s/core/config")
const StateConfig = Config.State

const Remotes = require("@s/remotes")
const Field = require("@s/movement/field")
const Farm = require("@s/tasks").Farm
const Materials = require("@s/features/materials").Run

const MenuTask = require("@s/tasks/main/2.menus")
const DoDialog = MenuTask.DoDialog
const Dialog = MenuTask.Dialog

const Services = require("@s/services")
const Player = Services.LocalPlayer
const RunService = Services.RunService
const Heartbeat = RunService.Heartbeat
const WaitWhile = Services.WaitWhile

const HOVER_HEIGHT = 18
const MAX_VALID_Y = 280
const MIN_VALID_Y = -40
const TICKET_COST = 50
const STICKBUG_COOLDOWN = 129600

local next_summon_check = 0
local last_valid_pos: Vector3?

const function click_gui_button(btn: GuiButton)
	for _, conn in getconnections(btn.MouseButton1Click) do
		conn:Fire()
	end
	for _, conn in getconnections(btn.Activated) do
		conn:Fire()
	end
end

const function find_dialog_option(keyword: string?, index_fallback: number?): GuiButton?
	const buttons: { GuiButton } = {}
	for _, desc in Dialog:GetDescendants() do
		if desc:IsA("GuiButton") and desc.Visible then
			table.insert(buttons, desc)
			if keyword then
				const txt_obj = desc:FindFirstChildWhichIsA("TextLabel") or desc
				const text = if txt_obj:IsA("TextLabel") or txt_obj:IsA("TextButton") then txt_obj.Text else ""
				if text:lower():find(keyword:lower(), 1, true) then
					return desc
				end
			end
		end
	end

	table.sort(buttons, function(a, b)
		return a.AbsolutePosition.Y < b.AbsolutePosition.Y
	end)

	if index_fallback and buttons[index_fallback] then
		return buttons[index_fallback]
	end

	return nil
end

const function handle_stop_everything(value: Types.ConfigValue?)
	if value == true then
		State.Active = false
		Context.Cancelled = true
		Context.Cancelled2 = true

		for _, name in { "StickBugHover", "AtlasTween", "AtlasTweenHold" } do
			const bv = State.Root:FindFirstChild(name)
			if bv then
				bv:Destroy()
			end
		end

		State.Root.AssemblyLinearVelocity = Vector3.zero
		if State.Notify then
			State.Notify("Stop Everything", "All tasks and movement paused.", { Type = "info" })
		end
	else
		State.Active = true
		if State.Notify then
			State.Notify("Resumed", "Tasks resumed.", { Type = "info" })
		end
	end
end

const function is_valid_position(pos: Vector3): boolean
	if pos.Y > MAX_VALID_Y or pos.Y < MIN_VALID_Y then
		return false
	end
	if math.abs(pos.X) > 1500 or math.abs(pos.Z) > 1500 then
		return false
	end
	return true
end

const function find_stickbug(): (Model?, BasePart?)
	const monsters = workspace:FindFirstChild("Monsters")
	if not monsters then
		return nil, nil
	end

	for _, mob in monsters:GetChildren() do
		if mob:IsA("Model") and mob.Name:find("Stick Bug", 1, true) then
			const root = mob:FindFirstChild("HumanoidRootPart") or mob.PrimaryPart or mob:FindFirstChildWhichIsA("BasePart")
			const hum = mob:FindFirstChildOfClass("Humanoid")
			if root and root:IsA("BasePart") and (not hum or hum.Health > 0) then
				return mob, root
			end
		end
	end

	return nil, nil
end

const function detect_field_at(pos: Vector3): string?
	const zones = workspace:FindFirstChild("FlowerZones")
	if not zones then
		return nil
	end

	local closest: string?
	local best_dist = 120

	for _, zone in zones:GetChildren() do
		if zone:IsA("BasePart") then
			const dist = (Vector3.new(pos.X, zone.Position.Y, pos.Z) - zone.Position).Magnitude
			if dist < best_dist then
				best_dist = dist
				closest = zone.Name
			end
		end
	end

	return closest
end

const function try_remote_summon(): boolean
	if StateConfig.stop_everything or (not StateConfig.stickbug_summon and not StateConfig.stickbug_tickets) then
		return false
	end

	if os.clock() < next_summon_check then
		return false
	end
	next_summon_check = os.clock() + 10

	if find_stickbug() then
		return false
	end

	const npc = workspace.NPCs:FindFirstChild("Stick Bug")
	if not npc then
		return false
	end

	const data = Remotes.Cache()
	const now = workspace:GetServerTimeNow()
	const last_time = data.MonsterTimes and data.MonsterTimes.StickBug or 0
	const on_cooldown = type(last_time) == "number" and (now - last_time) < STICKBUG_COOLDOWN

	if on_cooldown and not StateConfig.stickbug_tickets then
		return false
	end

	if on_cooldown and StateConfig.stickbug_tickets then
		const tickets = data.Eggs and data.Eggs.Tickets or 0
		if tickets < TICKET_COST then
			return false
		end
	end

	const text, color = Remotes.Button("NPCs", true, Player, npc)
	if not text then
		return false
	end

	const use_tickets = (color == "Red" or on_cooldown)
	if use_tickets and not StateConfig.stickbug_tickets then
		return false
	end

	const console = State.Console
	if console then
		console.Status(true, "Summoning", if use_tickets then "Stick Bug (Tickets)" else "Stick Bug")
	end

	Remotes.Button("NPCs", false, Player, npc)

	const visible = WaitWhile(function()
		return not Dialog.Visible
	end, 3)

	if visible and Dialog.Visible then
		task.wait(0.35)

		if use_tickets then
			-- Шаг 1: Ищем и нажимаем вторую кнопку (50 Tickets)
			const ticket_btn = find_dialog_option("50", 2)
			if ticket_btn then
				click_gui_button(ticket_btn)
				task.wait(0.6)

				-- Шаг 2: В окне подтверждения нажимаем Yes (первая кнопка)
				if Dialog.Visible then
					const yes_btn = find_dialog_option("yes", 1)
					if yes_btn then
						click_gui_button(yes_btn)
					else
						DoDialog()
					end
				end
			else
				DoDialog()
			end
		else
			-- Бесплатный призыв: стандартное прокликивание первой опции
			DoDialog()
			task.wait(0.5)
			if Dialog.Visible then
				DoDialog()
			end
		end

		next_summon_check = os.clock() + 25
		return true
	end

	return false
end

const function collect_stickbug_tokens(center_pos: Vector3)
	const field_name = detect_field_at(center_pos)
	if field_name then
		Field.Set(field_name)
	end

	const options: Types.Context = {
		NoFarm = true,
		LootOnly = true,
		LootTreats = true,
		SkipMask = true,
		SkipMats = true,
		SkipConvert = true,
		SkipSprinklers = true,
		SkipStatus = true,
		Origin = center_pos,
		Range = 65,
		IgnorePrio = true,
	}

	const old = table.clone(Context)
	const end_time = os.clock() + 2.5

	while not Context.Cancelled and not StateConfig.stop_everything and State.Active and StateConfig.autofarm and os.clock() < end_time do
		Farm(options)
		Heartbeat:Wait()
	end

	table.clear(Context)
	for k, v in old do
		Context[k] = v
	end
end

const function fight_stickbug(context: Types.Context): boolean
	const console = State.Console
	if console then
		console.Status(true, "Fighting", "Stick Bug")
	end

	local body_vel = State.Root:FindFirstChild("StickBugHover") :: BodyVelocity?
	if not body_vel then
		const bv = Instance.new("BodyVelocity")
		bv.Name = "StickBugHover"
		bv.MaxForce = Vector3.new(1e5, 1e5, 1e5)
		bv.Velocity = Vector3.zero
		bv.Parent = State.Root
		body_vel = bv
	end

	local last_token_sweep = 0

	while State.Active and not StateConfig.stop_everything and StateConfig.autofarm and StateConfig.stickbug and not context.Cancelled do
		if State.Humanoid.Health <= 0 then
			break
		end

		const mob, mob_root = find_stickbug()
		if not mob or not mob_root then
			if StateConfig.stickbug_tokens and last_valid_pos then
				if body_vel then
					body_vel:Destroy()
					body_vel = nil
				end
				collect_stickbug_tokens(last_valid_pos)
			end
			break
		end

		const mob_pos = mob_root.Position

		if is_valid_position(mob_pos) then
			last_valid_pos = mob_pos

			const stingers = if StateConfig.stingers then StateConfig.stingers_wl["Stick Bug"] else nil
			const starsaw = if StateConfig.starsaw then StateConfig.starsaw_wl["Stick Bug"] else nil
			if stingers or starsaw then
				Materials(context, {
					Skip = true,
					Stingers = stingers,
					StarSaw = starsaw,
				})
			end

			if StateConfig.stickbug_tokens and (os.clock() - last_token_sweep > 8) then
				last_token_sweep = os.clock()
				if body_vel then
					body_vel.Velocity = Vector3.zero
				end
				collect_stickbug_tokens(mob_pos)
				continue
			end

			const max_fly_speed = (StateConfig.tween_speed or 8) * 10
			const target_pos = mob_pos + Vector3.new(0, HOVER_HEIGHT, 0)
			const diff = target_pos - State.Root.Position
			const dist = diff.Magnitude

			if dist > 2 then
				const speed = math.clamp(dist * 6, 35, max_fly_speed)
				if body_vel then
					body_vel.Velocity = diff.Unit * speed
				end
			else
				if body_vel then
					body_vel.Velocity = Vector3.zero
				end
				State.Root.CFrame = CFrame.new(target_pos)
			end
		else
			const hold_pos = if last_valid_pos then (last_valid_pos + Vector3.new(0, HOVER_HEIGHT, 0)) else State.Root.Position
			const diff = hold_pos - State.Root.Position

			if body_vel then
				body_vel.Velocity = if diff.Magnitude > 2 then diff.Unit * 40 else Vector3.zero
			end
		end

		Heartbeat:Wait()
	end

	if body_vel and body_vel.Parent then
		body_vel:Destroy()
	end

	last_valid_pos = nil
	return true
end

Manager.Add("stickbug", function(context)
	if StateConfig.stop_everything then
		return true
	end

	try_remote_summon()

	if StateConfig.stickbug and find_stickbug() then
		return fight_stickbug(context)
	end

	return true
end, nil, { "Passive" })

const function refresh()
	const enabled = StateConfig.stickbug or StateConfig.stickbug_summon or StateConfig.stickbug_tickets
	next_summon_check = 0
	Manager.Cancel("stickbug", enabled, State.Task1, "Cancelled", true)
end

refresh()
Config.OnChange("stickbug", refresh)
Config.OnChange("stickbug_summon", refresh)
Config.OnChange("stickbug_tickets", refresh)
Config.OnChange("stop_everything", handle_stop_everything)

return nil
