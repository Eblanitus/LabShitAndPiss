-- Толпа жуков: живые тела в решателе на точках (CrowdSolver) и то, где жуку можно быть.
--
-- Модель врага анкорнута и двигается через PivotTo (см. EnemySpawner), физики у неё нет.
-- Поэтому тело жука здесь — хребет из точек со скоростью и массой, который ведёт общий
-- решатель: шары соседей не пересекаются, хребет держит форму, точки стоят на опоре, стенах и
-- постройках. Про маршруты, волны и бой модуль не знает ничего: он только разводит тела и
-- ставит пивот. Раскладка тела по точкам, связи и сон — в CrowdSolver.
--
-- Маршрут (EnemySpawner) отдаёт желаемую точку, Resolve превращает её в желаемую скорость и
-- возвращает решённый пивот, ход и наклон тела. Масса тела растёт с размером, если
-- PhysicsFX.crowd.massBySize, поэтому крупный раздвигает мелких. Любой взрыв толкает живых
-- (Crowd.Blast), а не только отдачу элемента через атрибут Push.
--
-- По горизонтали тела непроницаемы: шар одного не входит в шар другого. Высота — тяжесть,
-- пол, спины соседей и подъём по стенам построек. Границы пола, стены, постройки и стол
-- проверяются и здесь, по центру тела (Fits, FindFree, softBound): пролезет ли жук под
-- постройкой и найдётся ли место для появления.
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")
local RunService = game:GetService("RunService")

local Arena = require(ReplicatedStorage:WaitForChild("Arena"))
local Grid = require(ServerScriptService:WaitForChild("Grid"))
-- Рельеф пола: жук едет по бетону, а тот умеет подниматься и опускаться
-- (ямка Строителя, ландшафт Литосферы). Высотой жука распоряжается толкучка
-- (он может стоять на спине соседа), поэтому и уровень земли читается здесь же.
local ConcreteFloor = require(ServerScriptService:WaitForChild("ConcreteFloor"))
local TowerDebris = require(ServerScriptService:WaitForChild("TowerDebris"))
local EnemyStructures = require(ServerScriptService:WaitForChild("EnemyStructures"))
-- Габариты тела: капсула по ширине корпуса вдоль хода (см. EnemyBody.Footprint).
local EnemyBody = require(ReplicatedStorage:WaitForChild("EnemyBody"))
-- Скорость разворота тела: капсула доворачивает ровно так же, как видимый корпус.
local EnemyGait = require(ReplicatedStorage:WaitForChild("EnemyGait"))
-- Толпа на точках (план «Точечная физика жуков»): решатель и его числа.
local PhysicsFX = require(ReplicatedStorage:WaitForChild("PhysicsFX"))
local CrowdSolver = require(ServerScriptService:WaitForChild("CrowdSolver"))
local SOFT = PhysicsFX.crowd

-- Объёмы двух тел должны пересекаться по высоте хотя бы на столько, чтобы толкаться
-- (Fits/FindFree: проба места не встаёт в соседа, стоящего на другом уровне).
local VERTICAL_TOLERANCE = 0.1

local DEFAULT_RADIUS = 1.3 -- если у модели нет PrimaryPart и мерить нечего

-- Жёсткое ограничение границ: за столько проходов тело выводится из стены/постройки/стола.
local HARD_ITERATIONS = 3
-- Касание, а не перекрытие: проба места в Fits не считает касание въездом.
local TOUCH_TOLERANCE = 0.02 -- studs: касание, а не перекрытие

-- Запас к радиусу капсулы, studs: видимое тело вздрагивает и дышит вокруг маршрутной
-- точки (EnemyGait: вздрагивание, дыхание) — без запаса соседи касались бы с перехлёстом.
local BODY_CLEARANCE = 0.12

local Crowd = {}

-- Номер забега толкучки: растёт на каждом Clear. Спавн, который ждёт места у пролома,
-- сверяет его, чтобы не досыпать жука в уже следующий забег.
Crowd.epoch = 0

-- Поиск свободного места для появления (см. Crowd.FindFree): кольца с шагом в радиус тела.
local FREE_SEARCH_RINGS = 4

-- Живые жуки. Массив — для перебора всех, словарь — чтобы найти свою запись по модели.
local records = {}
local byModel = {}

-- Соседи ищутся по корзинам BUCKET x BUCKET studs, а не полным перебором: на 100 жуках
-- перебор — 10 000 проверок за кадр, и с объёмными телами толкучка съедала бы кадр сервера.
-- Запись перекладывается в корзину, только когда её центр перешёл границу.
local BUCKET = 4
local buckets = {}
local maxExtent = 0 -- самое далеко торчащее тело: до него и ищется сосед

local function bucketKey(x, z)
	return (math.floor(x / BUCKET) + 32768) * 65536 + math.floor(z / BUCKET) + 32768
end

local function unplace(record)
	local list = record.bucket and buckets[record.bucket]
	if list then
		local index = table.find(list, record)
		if index then
			list[index] = list[#list]
			list[#list] = nil
		end
	end
	record.bucket = nil
end

local function place(record)
	local key = bucketKey(record.x, record.z)
	if record.bucket == key then
		return
	end
	unplace(record)
	local list = buckets[key]
	if not list then
		list = {}
		buckets[key] = list
	end
	table.insert(list, record)
	record.bucket = key
end

-- Все, чей центр может оказаться ближе reach к точке (x, z). Выдаёт кандидатов с запасом
-- (корзины целиком), точное расстояние проверяет вызывающий.
local function around(x, z, reach)
	local found = {}
	local x0, x1 = math.floor((x - reach) / BUCKET), math.floor((x + reach) / BUCKET)
	local z0, z1 = math.floor((z - reach) / BUCKET), math.floor((z + reach) / BUCKET)
	for bx = x0, x1 do
		for bz = z0, z1 do
			local list = buckets[(bx + 32768) * 65536 + bz + 32768]
			if list then
				table.move(list, 1, #list, #found + 1, found)
			end
		end
	end
	return found
end

-- Решатель толпы на точках (создаётся ниже, у groundAt) и снятие тела из него.
-- Функции мягкой толпы объявлены здесь, а заданы ниже: им нужны groundAt и проверки границ.
local solver
local addSoft, resolveSoft
local function forgetSoft(record)
	local b = record.soft
	if b and solver then
		record.soft = nil
		local moved = solver:remove(b)
		if moved then
			moved.soft = b
		end
	end
end

-- Снять запись совсем: из списка, словаря и корзины.
local function forget(record)
	forgetSoft(record)
	byModel[record.model] = nil
	local index = table.find(records, record)
	if index then
		table.remove(records, index)
	end
	unplace(record)
end

-- Возрастающий номер. Он же порядок «кто на кого может залезть» (см. шапку) и заодно
-- очерёдность прихода: пришедший позже лезет на того, кто уже топчется у стены.
local nextId = 0

-- Границы берутся по самому краю пола, без отступа на радиус жука. Отступ выглядит
-- аккуратнее, но точка маршрута считается от центра клетки со случайным разбросом и может
-- лежать у самой границы: жук тянулся бы к недостижимой точке вечно — а на клетке выхода
-- это ещё и прорыв, который никогда не случится.
local HALF_CELL = Arena.cellSize / 2
local MIN_X, MAX_X, MIN_Z, MAX_Z

-- Пересчитываются при смене локации (Arena.OnChanged).
local function bindBounds()
	local southWest = Arena.ToWorld(1, 1)
	local northEast = Arena.ToWorld(Arena.cols, Arena.rows)
	MIN_X, MAX_X = southWest.X - HALF_CELL, northEast.X + HALF_CELL
	MIN_Z, MAX_Z = southWest.Z - HALF_CELL, northEast.Z + HALF_CELL
end
bindBounds()
Arena.OnChanged(bindBounds)

-- Пол арены — не всё, где жуку можно стоять: спавн теперь в дальнем конце коридора за
-- входом (Arena.spawn), и полоса коридора (Arena.lane) — тоже допустимое место. Точка
-- прижимается к ближайшему из двух прямоугольников: на полу всё как раньше, в коридоре
-- жука держат его бока.
local function clampXZ(x, z)
	local ax, az = math.clamp(x, MIN_X, MAX_X), math.clamp(z, MIN_Z, MAX_Z)
	local lane = Arena.lane
	if not lane or (ax == x and az == z) then
		return ax, az
	end
	local lx, lz = math.clamp(x, lane.minX, lane.maxX), math.clamp(z, lane.minZ, lane.maxZ)
	if (lx - x) ^ 2 + (lz - z) ^ 2 < (ax - x) ^ 2 + (az - z) ^ 2 then
		return lx, lz
	end
	return ax, az
end

-- Вне пола сетки нет: Arena.ToCell прижал бы точку коридора к крайней клетке, и постройка
-- у края пола «стояла» бы и в коридоре.
local function offFloor(x, z)
	return x < MIN_X or x > MAX_X or z < MIN_Z or z > MAX_Z
end

-- Стены и мебель у края пола. clampXZ держит на полу только ЦЕНТР жука, а тело свисает за
-- край. Где за краем вплотную стоит что-то твёрдое (западная стена, шкафы и стеллажи лаборатории),
-- отдача, взрыв или толкучка вдавливали жука в него до полкорпуса. Капсула тела не пускается
-- за ближнюю грань такой преграды — НАСТОЯЩЕЙ, а не за край пола: мебель стоит в 1–6 студах
-- за краем, и держать тело у края пола значило поставить невидимый барьер (так и было в e8feb21).
-- Где преграды нет (проём двери, пустой угол), край тела не держится — только центр, как раньше.
-- Кто уже вылез за грань (подброс, появление), того не выталкивают рывком, а только не пускают
-- дальше — как паника (EnemySpawner.fleeConfine).
--
-- Грани меряются один раз на локацию по габаритам деталей (их коробкам в мировых осях),
-- полосами по EDGE_STEP вдоль каждого края пола.
local EDGE_STEP = 2 -- studs: ширина полосы вдоль края
local EDGE_SEEK = 16 -- studs за краем пола, где ещё ищется преграда (полкорпуса Гиганта меньше)
local EDGE_INSET = 1 -- studs: грань может заходить на пол на столько (плинтус, стена ровно по краю)
local EDGE_FOLDERS = { "Walls", "Lab", "Service", "Corridor", "ElementProducer", "ReferenceBoard" }

-- side -> { [номер полосы] = координата ближней грани }; nil — преграды нет.
local edgeLimits = { minX = {}, maxX = {}, minZ = {}, maxZ = {} }

local function bindEdges()
	for _, limits in edgeLimits do
		table.clear(limits)
	end
	local location = Arena.Location()
	local floorY = Arena.floorY or 0
	for _, name in EDGE_FOLDERS do
		local folder = location:FindFirstChild(name)
		if folder then
			for _, part in folder:GetDescendants() do
				if part:IsA("BasePart") and part.Transparency < 1 then
					local cf, half = part.CFrame, part.Size / 2
					local function axis(v)
						return math.abs(cf.RightVector:Dot(v)) * half.X + math.abs(cf.UpVector:Dot(v)) * half.Y
							+ math.abs(cf.LookVector:Dot(v)) * half.Z
					end
					local c = cf.Position
					local hx, hy, hz = axis(Vector3.xAxis), axis(Vector3.yAxis), axis(Vector3.zAxis)
					-- Только то, что стоит на уровне тела: не потолок и не плитка пола.
					if c.Y - hy < floorY + 3 and c.Y + hy > floorY + 0.3 then
						local function mark(side, face, lo, hi, closer)
							local limits = edgeLimits[side]
							local minA = if side == "minX" or side == "maxX" then MIN_Z else MIN_X
							for band = math.floor((lo - minA) / EDGE_STEP), math.floor((hi - minA) / EDGE_STEP) do
								local current = limits[band]
								if current == nil or closer(face, current) then
									limits[band] = face
								end
							end
						end
						local function less(a, b)
							return a < b
						end
						local function more(a, b)
							return a > b
						end
						local minX, maxX, minZ, maxZ = c.X - hx, c.X + hx, c.Z - hz, c.Z + hz
						if minX >= MAX_X - EDGE_INSET and minX <= MAX_X + EDGE_SEEK then
							mark("maxX", minX, minZ, maxZ, less)
						end
						if maxX <= MIN_X + EDGE_INSET and maxX >= MIN_X - EDGE_SEEK then
							mark("minX", maxX, minZ, maxZ, more)
						end
						if minZ >= MAX_Z - EDGE_INSET and minZ <= MAX_Z + EDGE_SEEK then
							mark("maxZ", minZ, minX, maxX, less)
						end
						if maxZ <= MIN_Z + EDGE_INSET and maxZ >= MIN_Z - EDGE_SEEK then
							mark("minZ", maxZ, minX, maxX, more)
						end
					end
				end
			end
		end
	end
end
bindEdges()
Arena.OnChanged(bindEdges)

-- Самая строгая грань преграды вдоль отрезка [lo, hi] края side, или nil.
local function edgeLimit(side, lo, hi, closer)
	local limits = edgeLimits[side]
	local minA = if side == "minX" or side == "maxX" then MIN_Z else MIN_X
	local best = nil
	for band = math.floor((lo - minA) / EDGE_STEP), math.floor((hi - minA) / EDGE_STEP) do
		local face = limits[band]
		if face and (best == nil or closer(face, best)) then
			best = face
		end
	end
	return best
end

local function isLess(a, b)
	return a < b
end

local function isMore(a, b)
	return a > b
end

local function insideWalls(me, x, z, fx, fz)
	local r = me.radius
	local ax, bx = fx * me.front, fx * me.back
	local az, bz = fz * me.front, fz * me.back
	-- Габарит тела в мировых осях при центре (x, z).
	local loX, hiX = math.min(ax, bx) - r, math.max(ax, bx) + r
	local loZ, hiZ = math.min(az, bz) - r, math.max(az, bz) + r

	local wall = edgeLimit("maxX", z + loZ, z + hiZ, isLess)
	if wall then
		x = math.min(x, math.max(me.x, wall - hiX))
	end
	wall = edgeLimit("minX", z + loZ, z + hiZ, isMore)
	if wall then
		x = math.max(x, math.min(me.x, wall - loX))
	end
	wall = edgeLimit("maxZ", x + loX, x + hiX, isLess)
	if wall then
		z = math.min(z, math.max(me.z, wall - hiZ))
	end
	wall = edgeLimit("minZ", x + loX, x + hiX, isMore)
	if wall then
		z = math.max(z, math.min(me.z, wall - loZ))
	end
	return x, z
end

-- Спрашивается карта проходимости для тела жука (Grid.GetBlocker), а не занятость
-- самой клетки. На крупной сетке разницы не было: клетка была с жука размером,
-- и его центр у самой границы занятой клетки означал тело вплотную к постройке.
-- На мелкой по одной клетке (0.8) жук въезжал бы в стену почти целиком, пока его центр
-- не дойдёт до её клеток.
--
-- Постройка, под которой этот жук пролезает (подлаз, Grid.FitsUnder), ему не стена:
-- иначе толкучка выпихивала бы мелкого из-под Колбы обратно, куда маршрут его не ведёт.
--
-- bare — жук грызёт постройку и подходит к ней вплотную: запас на ширину тела (его рассчитали
-- под жука стандартной ширины) он не обязан держать — мелкий иначе жуёт воздух в метре от неё.
-- Тогда стеной служит только сам след постройки (Grid.GetOccupant).
local function occupied(x, z, me, bare)
	if offFloor(x, z) then
		return false
	end
	local cx, cz = Arena.ToCell(Vector3.new(x, 0, z))
	local blocker
	if bare then
		blocker = Grid.GetOccupant(cx, cz)
	else
		blocker = Grid.GetBlocker(cx, cz)
	end
	return blocker ~= nil and not (me and Grid.FitsUnder(blocker, me.bodyHeight))
end

-- А вот «жук ВНУТРИ постройки» — это уже занятость самой клетки, а не карта для тела.
-- Разница важна для caged ниже: по карте тела жук считался бы «запертым» просто потому,
-- что идёт вплотную к стене (разброс SCATTER как раз сдвигает его туда в узком проходе), —
-- и проверка построек снималась бы с него ровно там, где она нужна, и он бы въехал в стену.
local function insideBuilding(x, z)
	if offFloor(x, z) then
		return false
	end
	local cx, cz = Arena.ToCell(Vector3.new(x, 0, z))
	return Grid.GetOccupant(cx, cz) ~= nil
end

-- Стол клеток сетки не занимает (см. LabTable): он цель, а не преграда для маршрута.
-- Поэтому и occupied его не видит, и раньше толкучка вдавливала тех, кто грызёт его
-- край, прямо в стол: мелкий Мини целиком скрывался в столешнице — «коснулся и исчез».
-- Для тела же стол твёрдый: капсула выталкивается из его прямоугольника (Arena.tableHalf,
-- габарит в мировых осях). Грызть это не мешает: жук встаёт грызть дальше от центра
-- (LabTable.REACH больше полудлины стола), чем край стола плюс его морда.
local TABLE_SAMPLES = 5 -- точек вдоль оси капсулы: от брюшка до головы

-- Насколько капсула тела (ось от брюшка до головы, радиус radius) вдавлена в прямоугольник
-- и куда её выталкивать: глубина и единичная нормаль в XZ. Глубина 0 — не касается.
-- Общая для стола и следов построек: у обоих тело твёрдое, а габарит — прямоугольник в мировых осях.
local function rectPush(me, x, z, fx, fz, radius, minX, maxX, minZ, maxZ)
	local depth, nx, nz = 0, 0, 0
	for i = 0, TABLE_SAMPLES - 1 do
		local along = me.back + (me.front - me.back) * i / (TABLE_SAMPLES - 1)
		local px, pz = x + fx * along, z + fz * along
		local qx, qz = math.clamp(px, minX, maxX), math.clamp(pz, minZ, maxZ)
		local dx, dz = px - qx, pz - qz
		local distance = math.sqrt(dx * dx + dz * dz)
		if distance > 1e-3 then
			if radius - distance > depth then
				depth, nx, nz = radius - distance, dx / distance, dz / distance
			end
		else
			-- Точка внутри прямоугольника: наружу через ближайший край.
			local exits = {
				{ px - minX, -1, 0 }, { maxX - px, 1, 0 },
				{ pz - minZ, 0, -1 }, { maxZ - pz, 0, 1 },
			}
			local best = exits[1]
			for _, exit in exits do
				if exit[1] < best[1] then
					best = exit
				end
			end
			if best[1] + radius > depth then
				depth, nx, nz = best[1] + radius, best[2], best[3]
			end
		end
	end
	return depth, nx, nz
end

local function outOfTable(me, x, z, fx, fz)
	local half = Arena.tableHalf
	if not half or (half.X <= 0 and half.Z <= 0) then
		return x, z
	end
	local cx, cz = Arena.table.X, Arena.table.Z

	for _ = 1, HARD_ITERATIONS do
		local depth, nx, nz = rectPush(me, x, z, fx, fz, me.radius,
			cx - half.X, cx + half.X, cz - half.Z, cz + half.Z)
		if depth <= 0 then
			break
		end
		x += nx * (depth + 1e-3)
		z += nz * (depth + 1e-3)
	end
	return x, z
end

-- Тело в постройку не входит. Карта проходимости (occupied) держит от постройки только ЦЕНТР
-- жука — и запас в ней рассчитан на жука стандартной ширины: широкий Хмурый брон стоял центром
-- у края следа, а боком и носом сидел в постройке. С bare (жук упёрся грызть и подходит
-- вплотную, см. occupied) запаса нет совсем: толкучка соседей вдавливала грызущих в Пилу,
-- пока центр не касался следа, и тела наползали на неё.
--
-- Поэтому капсула выталкивается из настоящего следа (Grid.Footprints), как из стола. Радиус —
-- без BODY_CLEARANCE: грызущий останавливается носом в CHEW_CONTACT от грани (EnemySpawner),
-- а запас в зазор не считается. Под постройкой, под которой жук пролезает, он не мешает.
-- За кадр сдвигает не дальше BUILDING_PUSH_SPEED: перелёт в след, оставшийся с ходьбы
-- по запасу, снимается за пару кадров, а не рывком.
local BUILDING_SLACK = 0.25 -- studs: допустимое вдавливание, чтобы касание грызущего не дрожало
local BUILDING_PUSH_SPEED = 40 -- studs/сек: чтобы толпа не вдавила тело в постройку рывком

local function outOfBuildings(me, x, z, fx, fz, dt)
	local footprints = Grid.Footprints()
	if #footprints == 0 then
		return x, z
	end

	local radius = me.radius - BODY_CLEARANCE - BUILDING_SLACK
	-- Дальше этого от центра ни одна точка тела не достаёт: быстрый отсев далёких построек.
	local reach = radius + math.max(math.abs(me.front), math.abs(me.back))
	local startX, startZ = x, z
	local limit = BUILDING_PUSH_SPEED * dt

	for _ = 1, HARD_ITERATIONS do
		local depth, nx, nz = 0, 0, 0
		for _, rect in footprints do
			if x + reach > rect.minX and x - reach < rect.maxX
				and z + reach > rect.minZ and z - reach < rect.maxZ
				and not Grid.FitsUnder(rect.building, me.bodyHeight) then
				local d, dx, dz = rectPush(me, x, z, fx, fz, radius, rect.minX, rect.maxX, rect.minZ, rect.maxZ)
				if d > depth then
					depth, nx, nz = d, dx, dz
				end
			end
		end
		if depth <= 0 then
			break
		end
		x += nx * (depth + 1e-3)
		z += nz * (depth + 1e-3)
	end

	local moved = math.sqrt((x - startX) ^ 2 + (z - startZ) ^ 2)
	if moved > limit and moved > 0 then
		local share = limit / moved
		x = startX + (x - startX) * share
		z = startZ + (z - startZ) * share
	end
	return x, z
end

-- Ближайшие точки двух отрезков на плоскости XZ (Ericson, «Real-Time Collision Detection»).
-- Возвращает квадрат расстояния и обе точки: по ним строится нормаль выталкивания.
local function closestSegments(px, pz, qx, qz, rx, rz, sx, sz)
	local d1x, d1z = qx - px, qz - pz
	local d2x, d2z = sx - rx, sz - rz
	local ex, ez = px - rx, pz - rz
	local a = d1x * d1x + d1z * d1z
	local e = d2x * d2x + d2z * d2z
	local f = d2x * ex + d2z * ez
	local s, t

	if a <= 1e-6 and e <= 1e-6 then
		s, t = 0, 0
	elseif a <= 1e-6 then
		s, t = 0, math.clamp(f / e, 0, 1)
	else
		local c = d1x * ex + d1z * ez
		if e <= 1e-6 then
			t, s = 0, math.clamp(-c / a, 0, 1)
		else
			local b = d1x * d2x + d1z * d2z
			local denom = a * e - b * b
			s = denom > 1e-6 and math.clamp((b * f - c * e) / denom, 0, 1) or 0
			t = (b * s + f) / e
			if t < 0 then
				t, s = 0, math.clamp(-c / a, 0, 1)
			elseif t > 1 then
				t, s = 1, math.clamp((b - c) / a, 0, 1)
			end
		end
	end

	local c1x, c1z = px + d1x * s, pz + d1z * s
	local c2x, c2z = rx + d2x * t, rz + d2z * t
	local dx, dz = c1x - c2x, c1z - c2z
	return dx * dx + dz * dz, dx, dz
end

-- Перекрытие тела me (поставленного в x,z лицом fx,fz) с телом other там, где тот стоит.
-- > 0 — тела входят друг в друга. Вторым и третьим значением — единичная нормаль от
-- соседа к нам: вдоль неё и выталкивается.
local function penetration(me, x, z, fx, fz, other)
	local distSq, nx, nz = closestSegments(
		x + fx * me.back, z + fz * me.back, x + fx * me.front, z + fz * me.front,
		other.x + other.fx * other.back, other.z + other.fz * other.back,
		other.x + other.fx * other.front, other.z + other.fz * other.front
	)
	local reach = me.radius + other.radius
	if distSq >= reach * reach then
		return reach - math.sqrt(distSq), 0, 0
	end

	local distance = math.sqrt(distSq)
	if distance < 1e-3 then
		-- Оси тел пересеклись в точке: направление брать неоткуда, берём его из id —
		-- лишь бы у двоих оно было разным и не менялось от кадра к кадру.
		return reach - distance, math.cos(me.id), math.sin(me.id)
	end
	return reach - distance, nx / distance, nz / distance
end

-- Высота пивота над полом. Своя у модели (RideHeight, ставит EnemyModel), а не та, на какой
-- жука выпустили: высыпавшиеся из Носителя, осколки и вылупившиеся появляются на высоте
-- пивота родителя, севший Пеликан — на 1.5, и lift от этой точки держал их весь бой
-- в воздухе или по пояс в полу. Нет атрибута — по месту, как раньше.
local function liftOf(model, position)
	return model:GetAttribute("RideHeight") or (position.Y - ConcreteFloor.HeightAt(position.X, position.Z))
end

-- Ставит жука в толкучку. Высота над полом — его собственная (liftOf): высота спавна —
-- забота EnemySpawner и EnemyModel, дублировать её здесь константой значит завести второе
-- место, где её надо править.
function Crowd.Add(model)
	local pivot = model:GetPivot()
	local position = pivot.Position
	nextId += 1

	-- Габариты меряются один раз по видимому телу, а не по PrimaryPart: у шаблонного
	-- жука это служебный Root 1.4 studs, и толкучка по нему пускала крупных жуков друг в друга.
	local radius, front, back = EnemyBody.Footprint(model)
	-- Голова модели по +Z, а пивот маршрута развёрнут на 180° (см. EnemySpawner) —
	-- поэтому ход жука это -LookVector.
	local facing = -pivot.LookVector
	facing = Vector3.new(facing.X, 0, facing.Z)
	facing = facing.Magnitude > 1e-3 and facing.Unit or Vector3.zAxis

	local record = {
		model = model,
		id = nextId,
		radius = (radius or DEFAULT_RADIUS) + BODY_CLEARANCE,
		front = front or 0,
		back = back or 0,
		halfHeight = EnemyBody.HalfHeight(model),
		top = (EnemyBody.Shell(model)),
		bottom = select(2, EnemyBody.Shell(model)),
		bodyHeight = EnemyBody.TopHeight(model), -- высота спины: пролезет ли под постройкой
		groundY = position.Y,
		-- На сколько пивот жука выше поверхности под ним. Запоминается один раз в
		-- момент появления, а не берётся константой из спавнера: так толкучке не надо
		-- знать про ENEMY_Y, а вылупившийся в яме жук сразу считает свой уровень от дна ямы.
		lift = liftOf(model, position),
		x = position.X,
		y = position.Y,
		z = position.Z,
		fx = facing.X,
		fz = facing.Z,
	}
	-- Дальше этого от центра не торчит тело: грубый отсев соседей до точной проверки.
	record.extent = math.max(math.abs(record.front), math.abs(record.back)) + record.radius

	maxExtent = math.max(maxExtent, record.extent)

	table.insert(records, record)
	byModel[model] = record
	place(record)
	addSoft(record)
	return record
end

function Crowd.Remove(model)
	local record = byModel[model]
	if not record then
		return
	end

	forget(record)
end

-- Горизонтальное направление или nil, если его нет.
local function flatUnit(direction)
	if not direction then
		return nil
	end
	local length = math.sqrt(direction.X * direction.X + direction.Z * direction.Z)
	if length < 1e-3 then
		return nil
	end
	return direction.X / length, direction.Z / length
end

-- Запомнить позицию, не расталкиваясь. Нужно тому, кто на время выпал из толкучки —
-- жуку, который лезет через преграду (см. EnemySpawner). Его самого толкать некуда — он на
-- стене, и туда его привёл не маршрут, а таймер перелезания. Но соседи обязаны видеть,
-- где он на самом деле: без этого они будут расталкиваться об его призрака у подножия
-- всё время, пока он наверху.
--
-- Высота записывается такая же, какая у него есть: тогда стоящие внизу его не замечают
-- вовсе — тела, чьи объёмы не пересекаются по высоте, не толкаются (см. Resolve).
function Crowd.Park(model, position, facing)
	local record = byModel[model]
	if not record then
		return
	end
	if record.soft then
		local fx, fz = flatUnit(facing)
		solver:place(record.soft, position.X, position.Y, position.Z, fx, fz)
		record.softX, record.softY, record.softZ = position.X, position.Y, position.Z
	end

	record.x, record.y, record.z = position.X, position.Y, position.Z
	place(record)
	local fx, fz = flatUnit(facing)
	if fx then
		record.fx, record.fz = fx, fz
	end
end

-- Забывает всех разом — для рестарта забега (WaveRunner.clearArena сносит врагов пачкой,
-- и снимать их по одному значило бы полагаться на то, что ни один не потерян).
function Crowd.Clear()
	solver:clear()
	table.clear(records)
	table.clear(byModel)
	table.clear(buckets)
	Crowd.epoch += 1
end

-- Отменяет жуков, которые ещё ждут места у пролома (EnemySpawner), не трогая стоящих на поле:
-- промокод STOP обрывает волну, и очередь из неё выйти уже не должна.
function Crowd.CancelPending()
	Crowd.epoch += 1
end

-- Объём тела по высоте: от низа (пивот минус lift, на сколько пивот стоит над полом)
-- до верха спины (пивот плюс полувысота корпуса).
local function feetOf(record, y)
	return (y or record.y) - record.lift
end

local function topOf(record, y)
	return (y or record.y) + record.top
end

-- Толкаются, только пока объёмы пересекаются по высоте: под брюхом крупного жука мелкий
-- не проходит.
local function overlapsVertically(me, y, other)
	return feetOf(me, y) < topOf(other) - VERTICAL_TOLERANCE
		and feetOf(other) < topOf(me, y) - VERTICAL_TOLERANCE
end

-- Высота спины other над точкой (x, z) или nil, если точка не над ним: купол по видимому
-- панцирю (EnemyBody.BackHeight — та же формула у лап на клиенте). margin — толщина ступни.
local function shellTop(other, x, z, margin)
	local height = EnemyBody.BackHeight(x - other.x, z - other.z, other.fx, other.fz,
		other.radius - BODY_CLEARANCE, other.front, other.back, other.top, margin)
	return height and other.y + height
end

-- Пол под точкой: бетон (он двигается: ямы Строителя, Литосфера), поверх — обломки турелей
-- или постройки жуков (EnemyStructures), что выше.
local function groundAt(x, z)
	return ConcreteFloor.HeightAt(x, z) + math.max(TowerDebris.HeightAt(x, z), EnemyStructures.HeightAt(x, z))
end

-- ============ Толпа на точках ============
--
-- Жук — тело решателя (CrowdSolver): хребет из шаров с положением, скоростью и массой.
-- Запись толкучки держится по решателю: x/y/z/fx/fz в ней обновляет frameTick, старые
-- жуки, FindFree, Fits и турели видят его как обычного. Маршрут (EnemySpawner) не меняется:
-- он по-прежнему отдаёт желаемую точку, а Resolve превращает её в желаемую скорость и
-- возвращает решённый пивот. Решатель шагает один раз на всех — в первом Resolve кадра,
-- по желаниям прошлого кадра (отставание в кадр). Серверных лап нет: высоту дают тяжесть,
-- пол и спины соседей.

-- Центр тела держится на полу арены и в коридоре (как у старой толкучки). Твёрдое —
-- стены, мебель, постройки, стол — решатель держит сам, каждой точкой (шаг 3): карта
-- расстояний до стен и следы построек ниже.
local function softBound(me, x, z, fx, fz, h, above)
	x, z = clampXZ(x, z)
	me.x, me.z = x, z
	return x, z
end

-- Карта расстояний до неподвижных стен и мебели у края пола (те же детали, что у insideWalls:
-- папки EDGE_FOLDERS, на уровне тела). Запекается на локацию: клетки, накрытые деталью, —
-- твёрдые, дальше расстояние до границы двумя проходами (шаг 1 и диагональ √2).
local function bakeField()
	local cell = SOFT.fieldCell
	local lane = Arena.lane
	local minX, maxX, minZ, maxZ = MIN_X - EDGE_SEEK, MAX_X + EDGE_SEEK, MIN_Z - EDGE_SEEK, MAX_Z + EDGE_SEEK
	if lane then
		minX, maxX = math.min(minX, lane.minX - EDGE_SEEK), math.max(maxX, lane.maxX + EDGE_SEEK)
		minZ, maxZ = math.min(minZ, lane.minZ - EDGE_SEEK), math.max(maxZ, lane.maxZ + EDGE_SEEK)
	end
	local w = math.ceil((maxX - minX) / cell) + 1
	local h = math.ceil((maxZ - minZ) / cell) + 1
	local solid = table.create(w * h, false)
	local any = false

	local location = Arena.Location()
	local floorY = Arena.floorY or 0
	for _, name in EDGE_FOLDERS do
		local folder = location:FindFirstChild(name)
		if folder then
			for _, part in folder:GetDescendants() do
				if part:IsA("BasePart") and part.Transparency < 1 then
					local cf, half = part.CFrame, part.Size / 2
					local function axis(v)
						return math.abs(cf.RightVector:Dot(v)) * half.X + math.abs(cf.UpVector:Dot(v)) * half.Y
							+ math.abs(cf.LookVector:Dot(v)) * half.Z
					end
					local c = cf.Position
					local hx, hy, hz = axis(Vector3.xAxis), axis(Vector3.yAxis), axis(Vector3.zAxis)
					local pMinX, pMaxX, pMinZ, pMaxZ = c.X - hx, c.X + hx, c.Z - hz, c.Z + hz
					-- Только то, что за краем пола (как у insideWalls): мебель на самом полу
					-- маршрут не знает, и жуки упирались бы в неё.
					local beyond = (pMinX >= MAX_X - EDGE_INSET and pMinX <= MAX_X + EDGE_SEEK)
						or (pMaxX <= MIN_X + EDGE_INSET and pMaxX >= MIN_X - EDGE_SEEK)
						or (pMinZ >= MAX_Z - EDGE_INSET and pMinZ <= MAX_Z + EDGE_SEEK)
						or (pMaxZ <= MIN_Z + EDGE_INSET and pMaxZ >= MIN_Z - EDGE_SEEK)
					if beyond and c.Y - hy < floorY + 3 and c.Y + hy > floorY + 0.3 then
						local c0 = math.max(0, math.floor((c.X - hx - minX) / cell))
						local c1 = math.min(w - 1, math.ceil((c.X + hx - minX) / cell))
						local r0 = math.max(0, math.floor((c.Z - hz - minZ) / cell))
						local r1 = math.min(h - 1, math.ceil((c.Z + hz - minZ) / cell))
						for row = r0, r1 do
							for col = c0, c1 do
								-- Центр клетки внутри детали (по её осям, на высоте её середины).
								local at = cf:PointToObjectSpace(Vector3.new(minX + col * cell, c.Y, minZ + row * cell))
								if math.abs(at.X) <= half.X and math.abs(at.Z) <= half.Z and math.abs(at.Y) <= half.Y then
									solid[row * w + col + 1] = true
									any = true
								end
							end
						end
					end
				end
			end
		end
	end
	if not any then
		return nil
	end

	-- Расстояние от каждой клетки до ближайшей клетки другого рода (снаружи — до стены,
	-- внутри — до свободной), в studs.
	local DIAG = math.sqrt(2)
	local function transform(target)
		local d = table.create(w * h, math.huge)
		for i = 1, w * h do
			if solid[i] == target then
				d[i] = 0
			end
		end
		for row = 0, h - 1 do
			for col = 0, w - 1 do
				local i = row * w + col + 1
				local v = d[i]
				if col > 0 then v = math.min(v, d[i - 1] + 1) end
				if row > 0 then
					v = math.min(v, d[i - w] + 1)
					if col > 0 then v = math.min(v, d[i - w - 1] + DIAG) end
					if col < w - 1 then v = math.min(v, d[i - w + 1] + DIAG) end
				end
				d[i] = v
			end
		end
		for row = h - 1, 0, -1 do
			for col = w - 1, 0, -1 do
				local i = row * w + col + 1
				local v = d[i]
				if col < w - 1 then v = math.min(v, d[i + 1] + 1) end
				if row < h - 1 then
					v = math.min(v, d[i + w] + 1)
					if col < w - 1 then v = math.min(v, d[i + w + 1] + DIAG) end
					if col > 0 then v = math.min(v, d[i + w - 1] + DIAG) end
				end
				d[i] = v
			end
		end
		return d
	end
	local toWall, toFree = transform(true), transform(false)
	local data = table.create(w * h, 0)
	for i = 1, w * h do
		-- От центра клетки до границы — на полклетки меньше, чем до центра соседней.
		if solid[i] then
			data[i] = -(toFree[i] - 0.5) * cell
		else
			data[i] = (toWall[i] - 0.5) * cell
		end
	end
	return { x0 = minX, z0 = minZ, w = w, h = h, cell = cell, data = data }
end

-- Постройки для решателя: след каждой (Grid.Footprints) с абсолютным верхом (пол под ней
-- плюс атрибут Height; без него — не лезут) и щелью подлаза, и стол — до неба.
local function softBoxes()
	local list = {}
	for _, rect in Grid.Footprints() do
		local building = rect.building
		local height = building:GetAttribute("Height")
		local cx, cz = (rect.minX + rect.maxX) / 2, (rect.minZ + rect.maxZ) / 2
		table.insert(list, {
			minX = rect.minX, maxX = rect.maxX, minZ = rect.minZ, maxZ = rect.maxZ,
			top = if height then ConcreteFloor.HeightAt(cx, cz) + height else math.huge,
			gap = building:GetAttribute("CrawlGap") or 0,
		})
	end
	local half = Arena.tableHalf
	if half and (half.X > 0 or half.Z > 0) then
		local c = Arena.table
		table.insert(list, {
			minX = c.X - half.X, maxX = c.X + half.X, minZ = c.Z - half.Z, maxZ = c.Z + half.Z,
			top = math.huge, gap = 0,
		})
	end
	return list
end

local boxesDirty, fieldDirty = true, true
Grid.Changed.Event:Connect(function()
	boxesDirty = true
end)
Arena.OnChanged(function()
	boxesDirty, fieldDirty = true, true
end)

solver = CrowdSolver.new(SOFT, {
	ground = groundAt,
	turnStep = EnemyGait.TurnStep,
	bound = softBound,
})

function addSoft(record)
	-- Масса тела: базовая, а с massBySize — ещё и по площади тела. Крупный тяжелее,
	-- мелкий легче: лёгкого толпа и взрыв отбрасывают заметнее.
	local mass = SOFT.mass or 1
	if SOFT.massBySize then
		local size = (record.radius / SOFT.massRefRadius) ^ 2
		mass *= math.clamp(size, SOFT.massMin, SOFT.massMax)
	end
	record.baseMass = mass
	record.soft = solver:add(record, record.x, record.y, record.z, record.fx, record.fz,
		record.radius, record.front, record.back, record.top, record.lift, mass, record.bodyHeight)
	record.softX, record.softY, record.softZ = record.x, record.y, record.z
end

-- Отладка (Workspace.SoftCrowdDebug): шары на месте точек и строка в Output раз в
-- SOFT.debugEvery секунд.
local stats = {
	frames = 0, softTime = 0, softWorst = 0,
	substeps = 0, contacts = 0, inside = 0, lastPrint = os.clock(),
}
local frameAt = nil -- time() кадра, в котором решатель уже шагнул
local debugFolder = nil
local debugParts = {}

local function debugOn()
	return workspace:GetAttribute("SoftCrowdDebug") == true
end

-- Точка внутри постройки (по настоящему следу), стены или стола: так быть не должно.
-- Кто стоит на крыше постройки (лезет по разрешению), тот не внутри.
local function pointInside(me, x, z, y)
	local wall = solver:wallDistance(x, z)
	if wall and wall < 0 then
		return true
	end
	if occupied(x, z, me, true) then
		local blocker = Grid.GetOccupant(Arena.ToCell(Vector3.new(x, 0, z)))
		local height = blocker and blocker:GetAttribute("Height")
		return not (height and y - me.lift >= ConcreteFloor.HeightAt(x, z) + height - 0.1)
	end
	local half = Arena.tableHalf
	if half and (half.X > 0 or half.Z > 0) then
		return math.abs(x - Arena.table.X) < half.X and math.abs(z - Arena.table.Z) < half.Z
	end
	return false
end

local function drawDebug(dt)
	if not debugFolder or not debugFolder.Parent then
		debugFolder = Instance.new("Folder")
		debugFolder.Name = "SoftCrowdDebug"
		debugFolder.Parent = workspace
		table.clear(debugParts)
	end
	local parts, frames = {}, {}
	local used = 0
	for b = 1, solver.count do
		local me = solver.user[b]
		local n, point = solver:points(b)
		local inside = false
		for k = 1, n do
			local x, y, z, radius, center, half = point(k)
			used += 1
			local part = debugParts[used]
			if not part then
				part = Instance.new("Part")
				part.Anchored = true
				part.CanCollide = false
				part.CanQuery = false
				part.CanTouch = false
				part.CastShadow = false
				part.Material = Enum.Material.Neon
				part.Transparency = 0.6
				local mesh = Instance.new("SpecialMesh")
				mesh.MeshType = Enum.MeshType.Sphere
				mesh.Parent = part
				part.Parent = debugFolder
				debugParts[used] = part
			end
			local size = Vector3.new(radius * 2, half * 2, radius * 2)
			if part.Size ~= size then
				part.Size = size
			end
			local bad = not me.corpse and pointInside(me, x, z, y)
			inside = inside or bad
			part.Color = if bad then Color3.new(1, 0.2, 0.2)
				elseif me.corpse then Color3.new(0.55, 0.55, 0.55)
				else Color3.new(0.3, 1, 0.5)
			table.insert(parts, part)
			table.insert(frames, CFrame.new(x, y + center, z))
		end
		-- Точка в твёрдом дольше SOFT.insideAlarm — в счётчик (один раз на случай).
		if inside then
			local before = me.softInside or 0
			me.softInside = before + dt
			if before < SOFT.insideAlarm and me.softInside >= SOFT.insideAlarm then
				stats.inside += 1
			end
		else
			me.softInside = nil
		end
	end
	for i = used + 1, #debugParts do
		table.insert(parts, debugParts[i])
		table.insert(frames, CFrame.new(0, -1000, 0))
	end
	workspace:BulkMoveTo(parts, frames, Enum.BulkMoveMode.FireCFrameChanged)
end

local function printStats()
	local frames = math.max(stats.frames, 1)
	local softBodies, softPoints, softDead = solver.count, 0, 0
	for b = 1, solver.count do
		softPoints += solver.n[b]
		if solver.user[b].corpse then
			softDead += 1
		end
	end
	print(("[Толпа] точки: тел %d (трупов %d, точек %d), подшагов/кадр %.1f, контактов/подшаг %.0f, кадр %.2f мс (худший %.2f)"
		.. " · в твёрдом дольше %.0f с: %d"):format(
		softBodies, softDead, softPoints, stats.substeps / frames, stats.contacts / math.max(stats.substeps, 1),
		stats.softTime / frames * 1000, stats.softWorst * 1000,
		SOFT.insideAlarm, stats.inside))
	stats.frames, stats.softTime, stats.softWorst = 0, 0, 0
	stats.substeps, stats.contacts = 0, 0
end

-- Начало нового кадра: шагнуть решателем.
local function frameTick(dt)
	local now = time()
	if now == frameAt then
		return
	end
	local frameDt = if frameAt then now - frameAt else dt
	frameAt = now

	stats.frames += 1

	if solver.count > 0 then
		debug.profilebegin("CrowdSolver")
		local started = os.clock()
		if fieldDirty then
			fieldDirty = false
			solver:setField(bakeField())
		end
		if boxesDirty then
			boxesDirty = false
			solver:setBoxes(softBoxes())
		end
		-- Разрешение лезть живёт, пока маршрут его подтверждает (Crowd.Climb); забытое
		-- снимается, когда тело уже на полу — со стены и с крыши не сдёргивается.
		for b = 1, solver.count do
			local record = solver.user[b]
			if not record.corpse and record.softClimbAt and now - record.softClimbAt > SOFT.climbForget
				and solver:perchOf(b) == CrowdSolver.GROUND then
				record.softClimbAt = nil
				solver:allowClimb(b, 0, 0)
			end
		end
		solver.contacts = 0
		local subs = solver:step(frameDt)
		for b = 1, solver.count do
			local record = solver.user[b]
			if not record.corpse then
				local x, y, z, fx, fz = solver:pivot(b)
				record.x, record.y, record.z, record.fx, record.fz = x, y, z, fx, fz
				record.advance = solver:advance(b)
				place(record)
			end
		end
		-- Трупы (шаг 4): лёг или пролежал в толпе предельное время — точка покоя уходит
		-- владельцу (запись Corpses), тело из решателя снимается. С конца: снятие ставит
		-- на место снятого последнее тело, а оно уже пройдено.
		for b = solver.count, 1, -1 do
			local corpse = solver.user[b]
			if corpse.corpse and (solver:resting(b) or now - corpse.diedAt > SOFT.corpseMaxTime) then
				local x, y, z = solver:pivot(b)
				forgetSoft(corpse)
				if corpse.onRest then
					task.spawn(corpse.onRest, Vector3.new(x, y, z))
				end
			end
		end
		local spent = os.clock() - started
		debug.profileend()
		stats.softTime += spent
		stats.softWorst = math.max(stats.softWorst, spent)
		stats.substeps += subs
		stats.contacts += solver.contacts
	end

	if debugOn() then
		drawDebug(frameDt)
		if os.clock() - stats.lastPrint >= SOFT.debugEvery then
			stats.lastPrint = os.clock()
			printStats()
		end
	elseif debugFolder then
		debugFolder:Destroy()
		debugFolder = nil
		table.clear(debugParts)
	end
end

-- Трупы лежат в решателе и тогда, когда живых, которые его шагают (Resolve), уже нет:
-- кадр начинается и отсюда. Шаг всё равно один на кадр (frameTick смотрит на time()).
RunService.Heartbeat:Connect(function(dt)
	if solver.count > 0 then
		frameTick(dt)
	end
end)

-- Resolve мягкого жука: желаемая точка — в желаемую скорость, назад — решённый пивот,
-- ход и наклон тела (голова с тангажом и верх с креном — для кадра жука).
-- ram — Таран в разгоне: тяжелее, толпа его не держит.
function resolveSoft(me, desired, dt, facing, bare, ram)
	frameTick(dt)
	local b = me.soft
	if not b then
		return desired, facing
	end
	-- Толчки (шаг 2): Effects, пила и лента копят смещение в атрибуте Push, решатель
	-- забирает его целиком и превращает в скорость. Атрибут меняется дважды на толчок,
	-- а не каждый кадр, как при старом затухании.
	local model = me.model
	local push = model:GetAttribute("Push")
	if push then
		model:SetAttribute("Push", nil)
		solver:shove(b, push.X, push.Z)
	end
	local fx, fz = flatUnit(facing)
	local dx, dz = desired.X - me.softX, desired.Z - me.softZ
	-- Желаемая точка далеко от тела — жука переставили (перенос, поиск места): тело туда же.
	local snap = SOFT.snapDistance
	if dx * dx + dz * dz > snap * snap then
		local y = groundAt(desired.X, desired.Z) + me.lift
		solver:place(b, desired.X, y, desired.Z, fx, fz)
		me.x, me.y, me.z = desired.X, y, desired.Z
		dx, dz = 0, 0
	end
	local inv = if dt > 1e-4 then 1 / dt else 0
	-- Грызущий держится за постройку жвалами, Таран в разгоне несётся: обоих толпа почти
	-- не сдвигает.
	local heavy = if ram then SOFT.ramMass elseif model:GetAttribute("Chewing") then SOFT.holdMass else 1
	solver:drive(b, dx * inv, dz * inv, fx, fz, heavy)

	local x, y, z, ax, az = solver:pivot(b)
	me.softX, me.softY, me.softZ = x, y, z
	local lx, ly, lz, ux, uy, uz = solver:tilt(b)
	return Vector3.new(x, y, z), Vector3.new(ax, 0, az), Vector3.new(lx, ly, lz), Vector3.new(ux, uy, uz)
end

-- Мягкий жук умер (шаг 4). Возвращает, как летело тело: { velocity, spin } — с этим клиент
-- запускает тушу, или nil, если жук не в толпе на точках. keep — у жука остаётся тело:
-- тогда оно лежит в толпе трупом (живым помеха, его толкают), пока не остановится, и точка,
-- где оно легло, уходит в fall.rest(position) — его ставит вызывающий после Corpses.Leave.
-- push — добивающий толчок (studs/сек, Vector3): тело получает его до того, как стать трупом.
-- Без keep тела нет (давит, плавит, рвёт...) — из решателя оно уходит сразу.
function Crowd.Die(model, keep, push)
	local record = byModel[model]
	if not (record and record.soft) then
		return nil
	end
	local b = record.soft
	-- Недобранный толчок: элемент мог положить отброс в Push тем же ударом, что убил.
	local pending = model:GetAttribute("Push")
	if typeof(pending) == "Vector3" then
		model:SetAttribute("Push", nil)
		solver:shove(b, pending.X, pending.Z)
	end
	if push then
		solver:knock(b, push.X, push.Y, push.Z, 0)
	end
	local vx, vy, vz, spin = solver:velocity(b)
	local fall = { velocity = Vector3.new(vx, vy, vz), spin = spin }
	if keep then
		local corpse = { corpse = true, soft = b, diedAt = time(), lift = record.lift, bodyHeight = record.bodyHeight }
		record.soft = nil
		solver.user[b] = corpse
		solver:kill(b)
		function fall.rest(callback)
			corpse.onRest = callback
		end
	end
	Crowd.Remove(model)
	return fall
end

-- Ведёт ли жука толпа на точках.
function Crowd.IsSoft(model)
	local record = byModel[model]
	return record ~= nil and record.soft ~= nil
end

-- Бросок мягкого жука с начальной скоростью (подброс Атмосферы): дальше дуга решателя.
function Crowd.Launch(model, velocity)
	local record = byModel[model]
	if record and record.soft then
		solver:knock(record.soft, velocity.X, velocity.Y, velocity.Z, 0)
	end
end

-- Летит ли мягкий жук от толчка или броска.
function Crowd.Airborne(model)
	local record = byModel[model]
	return record ~= nil and record.soft ~= nil and solver:airborne(record.soft)
end

-- Ход мягкого жука без желания идти (в полёте): то же, что Resolve на месте.
function Crowd.Hold(model, dt)
	local record = byModel[model]
	if not (record and record.soft) then
		return nil
	end
	return resolveSoft(record, Vector3.new(record.softX, record.softY, record.softZ), dt, nil, false)
end

-- Маршрут велит мягкому жуку перелезть постройку: можно лезть со скоростью speed
-- (studs/сек) не выше height над полом. Звать каждый кадр, пока перелезание идёт.
function Crowd.Climb(model, speed, height)
	local record = byModel[model]
	if record and record.soft then
		solver:allowClimb(record.soft, speed, height)
		record.softClimbAt = time()
	end
end

-- Где мягкий жук: "ground", "wall" (лезет по стене постройки) или "top" (на крыше).
local PERCH_NAMES = { [CrowdSolver.GROUND] = "ground", [CrowdSolver.WALL] = "wall", [CrowdSolver.TOP] = "top" }
function Crowd.Perch(model)
	local record = byModel[model]
	if not (record and record.soft) then
		return nil
	end
	return PERCH_NAMES[solver:perchOf(record.soft)]
end

-- Скорость броска мягкого жука из from на высоту height с посадкой в to (по горизонтали).
function Crowd.TossVelocity(from, to, height)
	local vx, vy, vz = CrowdSolver.tossVelocity(SOFT, to.X - from.X, to.Z - from.Z, height)
	return Vector3.new(vx, vy, vz)
end

-- Встанет ли ещё не зарегистрированное тело в точку, ни в кого не въехав. Появиться
-- внутри соседа значило бы начать жизнь с перекрытием, которое потом снимается мягким
-- толчком секундами — ровно то, чего быть не должно.
local function probe(model, position)
	local radius, front, back = EnemyBody.Footprint(model)
	local facing = -model:GetPivot().LookVector
	local fx, fz = flatUnit(facing)
	return {
		id = 0,
		radius = (radius or DEFAULT_RADIUS) + BODY_CLEARANCE,
		front = front or 0,
		back = back or 0,
		halfHeight = EnemyBody.HalfHeight(model),
		top = (EnemyBody.Shell(model)),
		bottom = select(2, EnemyBody.Shell(model)),
		bodyHeight = EnemyBody.TopHeight(model), -- высота спины: пролезет ли под постройкой
		y = position.Y,
		groundY = position.Y, -- появляются на земле
		lift = liftOf(model, position),
		fx = fx or 0,
		fz = fz or 1,
	}
end

local function fitsProbe(me, x, z)
	local cx, cz = clampXZ(x, z)
	if cx ~= x or cz ~= z or occupied(x, z, me) then
		return false
	end
	local extent = math.max(math.abs(me.front), math.abs(me.back)) + me.radius
	for _, other in around(x, z, extent + maxExtent) do
		-- Сам себе не помеха: проба места для слезающего несёт его id.
		if other.id ~= me.id and other.model.Parent and overlapsVertically(me, me.y, other)
			and penetration(me, x, z, me.fx, me.fz, other) > TOUCH_TOLERANCE then
			return false
		end
	end
	return true
end

function Crowd.Fits(model, position)
	return fitsProbe(probe(model, position), position.X, position.Z)
end

-- Ближайшая к position точка, куда тело помещается, или nil (ищется по кольцам вокруг).
function Crowd.FindFree(model, position)
	local me = probe(model, position)
	if fitsProbe(me, position.X, position.Z) then
		return position
	end
	for ring = 1, FREE_SEARCH_RINGS do
		local distance = ring * me.radius
		local count = math.max(6, math.ceil(2 * math.pi * distance / me.radius))
		for step = 0, count - 1 do
			local angle = step / count * 2 * math.pi
			local x, z = position.X + math.cos(angle) * distance, position.Z + math.sin(angle) * distance
			if fitsProbe(me, x, z) then
				return Vector3.new(x, position.Y, z)
			end
		end
	end
	return nil
end

-- Взрыв толкает живых жуков: каждый в радиусе получает скорость от центра, обратно
-- пропорциональную своей массе (крупный сдвигается чуть, мелкий летит). Грызущий и Таран
-- держатся сами (тяжесть в решателе), отдельной блокировки нет. Трупы не трогаются: их
-- разносит прежний Effects/Corpses.
function Crowd.Blast(center, radius, power)
	power = power or 1
	if not center or not radius or radius <= 0 or power <= 0 then
		return
	end
	for _, record in records do
		local b = record.soft
		if b and not record.corpse then
			local dx, dz = record.x - center.X, record.z - center.Z
			local distance = math.sqrt(dx * dx + dz * dz)
			if distance < radius then
				local falloff = 1 - distance / radius
				local nx, nz
				if distance > 1e-3 then
					nx, nz = dx / distance, dz / distance
				else
					local angle = math.random() * 2 * math.pi
					nx, nz = math.cos(angle), math.sin(angle)
				end
				local mass = (record.baseMass or 1) * (solver.heavy[b] or 1)
				local reach = SOFT.blastDistance * power * falloff
				if reach > 1e-3 then
					local rawVh = CrowdSolver.knockVelocity(SOFT, reach)
					local vh = math.min(rawVh / mass, SOFT.maxSpeed)
					local vy = math.min(vh * SOFT.blastLift, SOFT.maxSpeed * 0.5)
					local spin = 0
					if vh > SOFT.tumbleFrom then
						spin = (vh - SOFT.tumbleFrom) * SOFT.tumble * (math.random() < 0.5 and -1 or 1)
					end
					solver:knock(b, nx * vh, vy, nz * vh, spin)
				end
			end
		end
	end
end

-- Куда жук на самом деле помещается. desired — точка, куда его ведёт маршрут (только XZ имеют
-- значение), facing — куда он хочет смотреть. Возвращается точка с учётом соседей, границ
-- и построек — вместе с высотой (по Y жуком распоряжается толкучка: стоять он может и на
-- спине соседа), — и направление, которое телу разрешено: если разворот в тесноте вогнал бы
-- его в соседа, жук остаётся как стоял.
--
-- bare — см. occupied: жук упёрся грызть постройку и может встать вплотную к её следу.
-- ram — Таран в разгоне (тяжелее для толпы).
--
-- У жука третье и четвёртое значение — голова с тангажом и верх с креном для кадра жука.
function Crowd.Resolve(model, desired, dt, facing, bare, ram)
	local me = byModel[model]
	if not me then
		return desired, facing
	end
	if me.soft then
		return resolveSoft(me, desired, dt, facing, bare, ram)
	end
	return desired, facing
end

return Crowd
