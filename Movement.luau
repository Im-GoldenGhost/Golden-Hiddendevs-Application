--[[
	Grappling movement system. 

	Features:
	- Physics based grappling using RopeConstraint
	- Metatable based architecture
	- Raycast targeting system
	- Directional dash ability
	- Dynamic FOV based on velocity
	- Player strafing while grappling

	This script demonstrates use of Roblox physics, CFrame math, TweenService, Coroutines, and Metatable OOP design.
]]

local GrappleController = {}
GrappleController.__index = GrappleController

function GrappleController.new(character)
	local self = setmetatable({}, GrappleController)

	-- Services
	self.UserInputService = game:GetService("UserInputService")
	self.TweenService = game:GetService("TweenService")
	self.RunService = game:GetService("RunService")
	
	-- Player 
	self.player = game.Players.LocalPlayer
	self.char = character
	self.humanoid = character:WaitForChild("Humanoid")
	self.humanoidRootPart = character:WaitForChild("HumanoidRootPart")
	self.camera = workspace.CurrentCamera
	self.mouse = self.player:GetMouse()

	-- Debounces
	self.hookDebounce = false
	self.abilityDebounce = false
	self.pulling = false

	-- Debounce Times
	self.hookDebounceTime = 0.2
	self.abilityDebounceTime = 0.5

	--[[
		dashSpeed is the velocity applied on a dash.
		maxSpeed is for the FOV scaling, while absoluteMaxSpeed is a hard clamp for movement speed.
	]]
	self.dashSpeed = 200
	self.maxSpeed = 300
	self.absoluteMaxSpeed = 400

	--[[
		pullMinDistance prevents hooking something that's too close.
		pullMaxDistance prevents hooking something that's too far.
	]]
	self.pullMinDistance = 20
	self.pullMaxDistance = 800
	self.raycastDistance = 1000

	--[[
		ropeWinchForce and ropeWinchSpeed together control how the grapple feels.
		ropeLengthDivider determines how close the player actually gets pulled to the target.
	]]
	
	self.ropeWinchForce = 35000
	self.ropeWinchSpeed = 500
	self.ropeLengthDivider = 8

	--[[
		The slow coroutine doesn't start immediately, it waits (tweenTime * slowStartMultiplier) seconds first so the first pull feels fast before the slowing starts.
		Each tick slowVelocityMultiplier is applied to the player's velocity.
	]]
	self.slowStartMultiplier = 3
	self.slowTime = 0.05
	self.slowVelocityMultiplier = 0.85

	-- Force applied when the player strafes mid-grapple.
	self.strafeForce = 1.5

	-- Tween duration is calculated as (distance / tweenSpeed), so far targets naturally take longer to reach while close ones feel snappy.
	self.tweenSpeed = 500

	--[[
    	FOV scales between minFOV and maxFOV based on the player's horizontal speed.
    	fovSmoothness is applied as a power to the speed alpha so the FOV curve eases in smoothly.
	]]
	
	self.minFOV = 70
	self.maxFOV = 105
	self.currentFOV = self.minFOV
	self.fovChangeSpeed = 0.10
	self.fovSmoothness = 2

	-- Sound IDs
	self.hookAttachSoundId = "rbxassetid://118662377115778"
	self.hookDetachSoundId = "rbxassetid://89929934857147"
	self.dashSoundId = "rbxassetid://136880713327520"

	-- hookMouseIcon swaps when hovering a hookable object so the player gets an indication about what they can attach to.
	self.defaultMouseIcon = "rbxassetid://9947313248"
	self.hookMouseIcon = "rbxassetid://9925913476"

	self.slowCoroutine = nil

	self.mouse.Icon = self.defaultMouseIcon

	self:Init()

	return self
end

--[[
	Creates a temporary sound instance, plays it, then lets Debris clean it up after 2 seconds.
	Parented to humanoidRootPart by default so it plays at the character's position.
]]
function GrappleController:PlaySound(soundId, parent)
	local sound = Instance.new("Sound")

	sound.SoundId = soundId
	sound.Parent = parent or self.humanoidRootPart

	sound:Play()
	game:GetService("Debris"):AddItem(sound, 2)
end


-- This function limits the player's horizontal speed so they don’t move too fast while grappling,
function GrappleController:CapSpeed()
	local v = self.humanoidRootPart.AssemblyLinearVelocity
	local horizontalV = Vector3.new(v.X, 0, v.Z)

	if horizontalV.Magnitude > self.absoluteMaxSpeed then
		local capped = horizontalV.Unit * self.absoluteMaxSpeed
		self.humanoidRootPart.AssemblyLinearVelocity = Vector3.new(capped.X, v.Y, capped.Z)
	end
end

--[[
	This is the main grapple function. It creates a RopeConstraint between the player and the target part, starts the winch tween to
	pull the player toward it, and launches the velocity drain coroutine to slow them down near the end.

	AlignOrientation is added to prevent the character from tumbling and spinning while the rope yanks them around.
	Without it, physics will freely rotate the character and can fling them in completely unintended directions.

	The humanoid is switched to Physics state so the RopeConstraint can move the character without resistance.
	The default states push back against external forces which makes the grapple feel slow or sluggish.
]]

function GrappleController:AttachHook(part, distance, position)
	self.pulling = true

	local attachment0 = Instance.new("Attachment")
	local attachment1 = Instance.new("Attachment")
	local rope = Instance.new("RopeConstraint")

	attachment0.Parent = self.humanoidRootPart
	attachment1.Parent = part

	-- Rope starts at full distance, then the tween shortens it to pull the player closer to the target part.
	rope.Parent = self.humanoidRootPart
	rope.Length = distance
	rope.WinchEnabled = true
	rope.WinchForce = self.ropeWinchForce
	rope.WinchSpeed = self.ropeWinchSpeed
	rope.Color = BrickColor.Black()
	rope.Visible = true
	rope.Attachment0 = attachment0
	rope.Attachment1 = attachment1

	local align = Instance.new("AlignOrientation")
	align.Mode = Enum.OrientationAlignmentMode.OneAttachment
	align.Attachment0 = attachment0
	align.RigidityEnabled = true
	align.MaxTorque = math.huge
	align.Parent = self.humanoidRootPart

	local tweenTime = distance / self.tweenSpeed
	local tweenInfo = TweenInfo.new(tweenTime, Enum.EasingStyle.Linear, Enum.EasingDirection.Out)
	local PullTween = self.TweenService:Create(rope, tweenInfo, {Length = distance / self.ropeLengthDivider})

	self.humanoid:ChangeState(Enum.HumanoidStateType.Physics)
	PullTween:Play()

	self:PlaySound(self.hookAttachSoundId)

	--[[
		This coroutine gradually drains the player's speed once they're near the targetso they don't slam into the surface at a high speed.
		The initial delay lets the pull feel fast and responsive before the drag starts bringing their speed down.
	]]
	self.slowCoroutine = coroutine.create(function()
		task.wait(tweenTime * self.slowStartMultiplier)
		while self.pulling do
			task.wait(self.slowTime)
			self.humanoidRootPart.AssemblyLinearVelocity *= self.slowVelocityMultiplier
		end
	end)

	coroutine.resume(self.slowCoroutine)
end

--[[
	Cleans up everything created by AttachHook and returns the character
	to normal Freefall physics so gravity and normal movement take over.
	Also stops any active pull slowdown.
]]
function GrappleController:DetachHook(rope)

	self.hookDebounce = true
	self.pulling = false

	if self.slowCoroutine then
		coroutine.close(self.slowCoroutine)
		self.slowCoroutine = nil
	end

	if rope then
		if rope.Attachment0 then rope.Attachment0:Destroy() end
		if rope.Attachment1 then rope.Attachment1:Destroy() end
		rope:Destroy()
	end

	local align = self.humanoidRootPart:FindFirstChildOfClass("AlignOrientation")
	if align then align:Destroy() end

	self.humanoid:ChangeState(Enum.HumanoidStateType.Freefall)
	self:PlaySound(self.hookDetachSoundId)

	task.wait(self.hookDebounceTime)
	self.hookDebounce = false
end

--[[
	This function converts the 2D mouse screen position into a 3D ray and checks
	whether it hits a part tagged with the Hook attribute. UserInputService is used over Mouse.Hit because it behaves more reliably.
	If the hit part is within the allowed distance range, AttachHook is called.
]]
function GrappleController:MouseRaycast()

	local mousePosition = self.UserInputService:GetMouseLocation()
	local mouseRay = self.camera:ViewportPointToRay(mousePosition.X, mousePosition.Y)

	local params = RaycastParams.new()
	params.FilterDescendantsInstances = {self.char} -- Exclude self so we don't hook our own parts
	params.FilterType = Enum.RaycastFilterType.Exclude

	local result = workspace:Raycast(mouseRay.Origin, mouseRay.Direction * self.raycastDistance, params)

	if result and result.Instance and result.Instance:GetAttribute("Hook") then
		local resultPart = result.Instance
		local distance = (self.humanoidRootPart.Position - resultPart.Position).Magnitude
		local resultPosition = result.Position

		if distance < self.pullMaxDistance and distance > self.pullMinDistance then
			self:AttachHook(resultPart, distance, resultPosition)
		end
	end
end

--[[
	This function Instantly pushes the player in a specified direction relative to the camera.
	The velocity is applied immediately and the dash sound is played.
]]

function GrappleController:Dash(direction)
	local lookVector = self.camera.CFrame.LookVector
	local rightVector = self.camera.CFrame.RightVector

	if direction == "Forward" then
		self.humanoidRootPart.AssemblyLinearVelocity = lookVector * self.dashSpeed
	elseif direction == "Right" then
		self.humanoidRootPart.AssemblyLinearVelocity = rightVector * self.dashSpeed
	elseif direction == "Left" then
		self.humanoidRootPart.AssemblyLinearVelocity = -rightVector * self.dashSpeed
	elseif direction == "Backward" then
		self.humanoidRootPart.AssemblyLinearVelocity = -lookVector * self.dashSpeed
	end

	self:PlaySound(self.dashSoundId)
end

function GrappleController:Init()

	self.UserInputService.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 then

			if self.hookDebounce then return end
			self:MouseRaycast()

		elseif input.KeyCode == Enum.KeyCode.Q then
			if self.abilityDebounce then return end
			if self.hookDebounce then return end -- Prevent dashing right as a grapple ends
			if self.pulling then return end -- Dash and grapple would fight each other

			--[[
				Convert the player’s movement direction from world space into camera space so that forward always means the direction the camera is looking.
				If the player isn’t moving, MoveDirection is (0,0,0) and normalizzing a zero vector gives NaN, so we just default to forward.
			]]	
			
			local moveDir = self.camera.CFrame:VectorToObjectSpace(self.humanoid.MoveDirection).Unit
			local moveDirection

			if moveDir.Magnitude ~= moveDir.Magnitude then -- Check for NaN.
				moveDirection = "Forward"
			else
				if math.abs(moveDir.X) > math.abs(moveDir.Z) then
					moveDirection = moveDir.X < 0 and "Left" or "Right"
				else
					moveDirection = moveDir.Z < 0 and "Forward" or "Backward"
				end
			end

			self.abilityDebounce = true
			self:Dash(moveDirection)

			task.wait(self.abilityDebounceTime)
			self.abilityDebounce = false
		end
	end)

	self.UserInputService.InputEnded:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 then
			local rope = self.humanoidRootPart:FindFirstChild("RopeConstraint")
			
			-- InputEnded fires on every mouse release even ones that didn't start a grapple, so we check for the rope before calling DetachHook.
			if rope then
				self:DetachHook(rope)
			end
		end
	end)

	--[[
		RenderStepped runs every frame before rendering which makes it the right place for FOV updates, speed capping, and strafing since all of these
		need to respond instantly and update based on the characters current position, camera's current state, etc.
	]]

	self.RunService.RenderStepped:Connect(function()
		local v = self.humanoidRootPart.Velocity
		local speed = Vector3.new(v.X, 0, v.Z).Magnitude -- Horizontal only, vertical speed shouldn't affect FOV

		--[[
			Calculate the player's speed from 0 to 1, then use fovSmoothness to make FOV changes gradual.
			Smoothly update the camera FOV so it doesn't jump suddenly.
		]]
		
		local alpha = math.clamp(speed / self.maxSpeed, 0, 1)
		alpha = alpha ^ self.fovSmoothness

		local targetFOV = self.minFOV + (self.maxFOV - self.minFOV) * alpha
		self.currentFOV += (targetFOV - self.currentFOV) * self.fovChangeSpeed
		self.camera.FieldOfView = self.currentFOV

		self:CapSpeed()

		--[[
			This section handles strafing while the player is being pulled.
			It checks for A/D input and adds a small force along the cameras right vector so the player can move around objects mid-grapple.
			Velocity is added to rather than set so the strafe doesn't fight the rope's pull direction.
		]]
		
		if self.pulling then
			local moveForce = 0

			if self.UserInputService:IsKeyDown(Enum.KeyCode.A) or self.UserInputService:IsKeyDown(Enum.KeyCode.Left) then
				moveForce = -1
			elseif self.UserInputService:IsKeyDown(Enum.KeyCode.D) or self.UserInputService:IsKeyDown(Enum.KeyCode.Right) then
				moveForce = 1
			end

			if moveForce ~= 0 then
				self.humanoidRootPart.AssemblyLinearVelocity += self.camera.CFrame.RightVector * moveForce * self.strafeForce
			end
		end

		--[[
			This section checks if the mouse is pointing at a part. 
			If it is it checks if the part can be hooked and if it's within the minimum distance required to hook onto. 
			If it's in range, and pointing onto a hookable part, it changes the mouse icon to an indicator icon to let the player know they can hook.
		]]
				
		if self.mouse.Target then
			local distance = (self.mouse.Target.Position - self.humanoidRootPart.Position).Magnitude
			if self.mouse.Target:GetAttribute("Hook") and distance < self.pullMaxDistance and distance > self.pullMinDistance then
				self.mouse.Icon = self.hookMouseIcon
			else
				self.mouse.Icon = self.defaultMouseIcon
			end
		else
			self.mouse.Icon = self.defaultMouseIcon
		end

	end)

end

GrappleController.new(script.Parent)
