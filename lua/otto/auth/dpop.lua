--- Pure-LuaJIT NIST P-256 (ES256) key generation and RFC 9449 DPoP proof signing.

local util = require('otto.util')

local M = {}

local BASE = 65536
local LIMBS = 16

local function base64url_encode(bytes) return (vim.base64.encode(bytes):gsub('%+', '-'):gsub('/', '_'):gsub('=+$', '')) end

local function base64url_decode(str)
  local normalized = str:gsub('-', '+'):gsub('_', '/')
  local remainder = #normalized % 4
  if remainder > 0 then normalized = normalized .. string.rep('=', 4 - remainder) end
  local ok, decoded = pcall(vim.base64.decode, normalized)
  return ok and decoded or nil
end

local function hex_to_bytes(hex)
  return (hex:gsub('..', function(cc) return string.char(tonumber(cc, 16)) end))
end

local function bytes_to_bn(bytes)
  assert(#bytes == 32, 'expected 32-byte big-endian integer')
  local r = {}
  for i = 1, LIMBS do
    local hi, lo = bytes:byte(33 - 2 * i, 34 - 2 * i)
    r[i] = hi * 256 + lo
  end
  return r
end

local function bn_to_bytes(a)
  local chars = {}
  for i = LIMBS, 1, -1 do
    local v = a[i]
    chars[#chars + 1] = string.char(math.floor(v / 256), v % 256)
  end
  return table.concat(chars)
end

local function hex_to_bn(hex) return bytes_to_bn(hex_to_bytes(hex)) end

local function bn_is_zero(a)
  for i = 1, LIMBS do
    if a[i] ~= 0 then return false end
  end
  return true
end

local function bn_cmp(a, b)
  for i = LIMBS, 1, -1 do
    if a[i] ~= b[i] then return a[i] > b[i] and 1 or -1 end
  end
  return 0
end

local function bn_sub_raw(a, b)
  local r, borrow = {}, 0
  for i = 1, LIMBS do
    local diff = a[i] - b[i] - borrow
    if diff < 0 then
      r[i] = diff + BASE
      borrow = 1
    else
      r[i] = diff
      borrow = 0
    end
  end
  return r, borrow
end

local function bn_add_mod(a, b, m)
  local r, carry = {}, 0
  for i = 1, LIMBS do
    local sum = a[i] + b[i] + carry
    if sum >= BASE then
      r[i] = sum - BASE
      carry = 1
    else
      r[i] = sum
      carry = 0
    end
  end
  if carry ~= 0 or bn_cmp(r, m) >= 0 then r = bn_sub_raw(r, m) end
  return r
end

local function bn_sub_mod(a, b, m)
  local r, borrow = bn_sub_raw(a, b)
  if borrow ~= 0 then
    local carry = 0
    for i = 1, LIMBS do
      local sum = r[i] + m[i] + carry
      if sum >= BASE then
        r[i] = sum - BASE
        carry = 1
      else
        r[i] = sum
        carry = 0
      end
    end
  end
  return r
end

local function bn_bit(a, bit_idx)
  local limb = math.floor(bit_idx / 16) + 1
  local shift = bit_idx % 16
  return math.floor(a[limb] / (2 ^ shift)) % 2 == 1
end

local function new_mon_ctx(m)
  local inv = 1
  local m0 = m[1]
  for _ = 1, 4 do
    inv = (inv * (2 - m0 * inv)) % BASE
  end
  local m0_inv = -inv % BASE

  local one = { 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }
  local one_mon = one
  for _ = 1, 256 do
    one_mon = bn_add_mod(one_mon, one_mon, m)
  end
  local r2 = one_mon
  for _ = 1, 256 do
    r2 = bn_add_mod(r2, r2, m)
  end

  local two = { 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }
  return { m = m, m0_inv = m0_inv, one = one, one_mon = one_mon, r2 = r2, m_minus_2 = bn_sub_raw(m, two) }
end

local function mon_mul(a, b, ctx)
  local m, m0_inv = ctx.m, ctx.m0_inv
  local t = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }
  for i = 1, LIMBS do
    local ai = a[i]
    local c = 0
    for j = 1, LIMBS do
      local s = t[j] + ai * b[j] + c
      t[j] = s % BASE
      c = math.floor(s / BASE)
    end
    local s17 = t[17] + c
    t[17] = s17 % BASE
    t[18] = math.floor(s17 / BASE)

    local u = (t[1] * m0_inv) % BASE
    local c2 = math.floor((t[1] + u * m[1]) / BASE)
    for j = 2, LIMBS do
      local s = t[j] + u * m[j] + c2
      t[j - 1] = s % BASE
      c2 = math.floor(s / BASE)
    end
    local s17_2 = t[17] + c2
    t[16] = s17_2 % BASE
    t[17] = t[18] + math.floor(s17_2 / BASE)
    t[18] = 0
  end
  local r = {}
  for i = 1, LIMBS do
    r[i] = t[i]
  end
  if t[17] ~= 0 or bn_cmp(r, m) >= 0 then r = bn_sub_raw(r, m) end
  return r
end

local function to_mon(a, ctx) return mon_mul(a, ctx.r2, ctx) end
local function from_mon(a, ctx) return mon_mul(a, ctx.one, ctx) end

local function mon_inv(a_mon, ctx)
  local acc = ctx.one_mon
  local exp = ctx.m_minus_2
  for bit_idx = 255, 0, -1 do
    acc = mon_mul(acc, acc, ctx)
    if bn_bit(exp, bit_idx) then acc = mon_mul(acc, a_mon, ctx) end
  end
  return acc
end

-- NIST P-256 (secp256r1) parameters
local P = hex_to_bn('ffffffff00000001000000000000000000000000ffffffffffffffffffffffff')
local N = hex_to_bn('ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551')
local P_CTX = new_mon_ctx(P)
local N_CTX = new_mon_ctx(N)
local GX_MON = to_mon(hex_to_bn('6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296'), P_CTX)
local GY_MON = to_mon(hex_to_bn('4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5'), P_CTX)
local ZERO = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }
local INF = { ZERO, ZERO, ZERO }

local function fp_add(a, b) return bn_add_mod(a, b, P) end
local function fp_sub(a, b) return bn_sub_mod(a, b, P) end
local function fp_mul(a, b) return mon_mul(a, b, P_CTX) end
local function fp_sqr(a) return mon_mul(a, a, P_CTX) end

-- Jacobian doubling (a = -3, EFD dbl-2001-b)
local function point_double(pt)
  local x1, y1, z1 = pt[1], pt[2], pt[3]
  if bn_is_zero(z1) or bn_is_zero(y1) then return INF end
  local delta = fp_sqr(z1)
  local gamma = fp_sqr(y1)
  local beta = fp_mul(x1, gamma)
  local t = fp_mul(fp_sub(x1, delta), fp_add(x1, delta))
  local alpha = fp_add(fp_add(t, t), t)
  local beta2 = fp_add(beta, beta)
  local beta4 = fp_add(beta2, beta2)
  local beta8 = fp_add(beta4, beta4)
  local x3 = fp_sub(fp_sqr(alpha), beta8)
  local z3 = fp_sub(fp_sub(fp_sqr(fp_add(y1, z1)), gamma), delta)
  local gamma2 = fp_sqr(gamma)
  local g2 = fp_add(gamma2, gamma2)
  local g4 = fp_add(g2, g2)
  local g8 = fp_add(g4, g4)
  local y3 = fp_sub(fp_mul(alpha, fp_sub(beta4, x3)), g8)
  return { x3, y3, z3 }
end

-- Mixed Jacobian + Affine addition (EFD madd-2007-bl)
local function point_add_affine(pt, x2, y2)
  local x1, y1, z1 = pt[1], pt[2], pt[3]
  if bn_is_zero(z1) then return { x2, y2, P_CTX.one_mon } end
  local z1z1 = fp_sqr(z1)
  local u2 = fp_mul(x2, z1z1)
  local s2 = fp_mul(y2, fp_mul(z1, z1z1))
  local h = fp_sub(u2, x1)
  local s2_y1 = fp_sub(s2, y1)
  if bn_is_zero(h) then
    if bn_is_zero(s2_y1) then return point_double(pt) end
    return INF
  end
  local hh = fp_sqr(h)
  local i = fp_add(hh, hh)
  i = fp_add(i, i)
  local j = fp_mul(h, i)
  local r = fp_add(s2_y1, s2_y1)
  local v = fp_mul(x1, i)
  local x3 = fp_sub(fp_sub(fp_sqr(r), j), fp_add(v, v))
  local y1j = fp_mul(y1, j)
  local y3 = fp_sub(fp_mul(r, fp_sub(v, x3)), fp_add(y1j, y1j))
  local z3 = fp_sub(fp_sub(fp_sqr(fp_add(z1, h)), z1z1), hh)
  return { x3, y3, z3 }
end

local function scalar_mul_g(k)
  local acc = INF
  for bit_idx = 255, 0, -1 do
    acc = point_double(acc)
    if bn_bit(k, bit_idx) then acc = point_add_affine(acc, GX_MON, GY_MON) end
  end
  local z_inv = mon_inv(acc[3], P_CTX)
  local z_inv2 = fp_sqr(z_inv)
  local x = from_mon(fp_mul(acc[1], z_inv2), P_CTX)
  local y = from_mon(fp_mul(acc[2], fp_mul(z_inv2, z_inv)), P_CTX)
  return x, y
end

local function random_scalar()
  while true do
    local cand = bytes_to_bn(assert(vim.uv.random(32)))
    if not bn_is_zero(cand) and bn_cmp(cand, N) < 0 then return cand end
  end
end

--- @class otto.auth.EcPrivateJwk
--- @field kty 'EC'
--- @field crv 'P-256'
--- @field x string
--- @field y string
--- @field d string

--- Validate that a stored table has all required P-256 private JWK fields.
--- @param key any
--- @return otto.auth.EcPrivateJwk?
function M.validate_key(key)
  if type(key) ~= 'table' then return nil end
  if key.kty ~= 'EC' or key.crv ~= 'P-256' then return nil end
  if type(key.x) ~= 'string' or type(key.y) ~= 'string' or type(key.d) ~= 'string' then return nil end
  local d_bytes = base64url_decode(key.d)
  if not d_bytes or #d_bytes ~= 32 then return nil end
  return { kty = 'EC', crv = 'P-256', x = key.x, y = key.y, d = key.d }
end

--- Generate a new P-256 key pair as a minimal private JWK (`kty`, `crv`, `x`, `y`, `d`).
--- @return otto.auth.EcPrivateJwk
function M.create_key()
  local d = random_scalar()
  local x, y = scalar_mul_g(d)
  return {
    kty = 'EC',
    crv = 'P-256',
    x = base64url_encode(bn_to_bytes(x)),
    y = base64url_encode(bn_to_bytes(y)),
    d = base64url_encode(bn_to_bytes(d)),
  }
end

--- Sign `message` with ES256 (ECDSA P-256 + SHA-256), returning raw 64-byte `R||S`.
--- @param key otto.auth.EcPrivateJwk
--- @param message string
--- @return string
function M.sign_es256(key, message)
  local d_bytes = assert(base64url_decode(key.d), 'invalid P-256 private key')
  local d = bytes_to_bn(d_bytes)
  local z = bytes_to_bn(hex_to_bytes(vim.fn.sha256(message)))
  if bn_cmp(z, N) >= 0 then z = bn_sub_raw(z, N) end

  local d_mon = to_mon(d, N_CTX)
  while true do
    local k = random_scalar()
    local rx = scalar_mul_g(k)
    local r = bn_cmp(rx, N) >= 0 and bn_sub_raw(rx, N) or rx
    if not bn_is_zero(r) then
      local k_inv_mon = mon_inv(to_mon(k, N_CTX), N_CTX)
      local rd = from_mon(mon_mul(to_mon(r, N_CTX), d_mon, N_CTX), N_CTX)
      local z_plus_rd = bn_add_mod(z, rd, N)
      local s = from_mon(mon_mul(k_inv_mon, to_mon(z_plus_rd, N_CTX), N_CTX), N_CTX)
      if not bn_is_zero(s) then return bn_to_bytes(r) .. bn_to_bytes(s) end
    end
  end
end

--- Build a signed RFC 9449 DPoP proof JWT for `htu` (`POST` by default).
--- @param key otto.auth.EcPrivateJwk
--- @param opts { htu: string, htm?: string, jti: string, nonce?: string, iat?: integer }
--- @return string
function M.create_proof(key, opts)
  local header = {
    typ = 'dpop+jwt',
    alg = 'ES256',
    jwk = { kty = key.kty, crv = key.crv, x = key.x, y = key.y },
  }
  local payload = {
    jti = opts.jti,
    htm = opts.htm or 'POST',
    htu = opts.htu,
    iat = opts.iat or math.floor(util.epoch_ms() / 1000),
    nonce = opts.nonce,
  }
  local signing_input = base64url_encode(vim.json.encode(header)) .. '.' .. base64url_encode(vim.json.encode(payload))
  return signing_input .. '.' .. base64url_encode(M.sign_es256(key, signing_input))
end

return M
