
-- test hook (inert on a Core: nothing defines ATV_TEST_HOOK there)
if type(rawget(_G, "ATV_TEST_HOOK")) == "function" then
  ATV_TEST_HOOK({ C = C, runTask = runTask, OP = OP, TLV = TLV, BP = BP, DNS = DNS, Link = Link, S = S,
    rtiPayload = rtiPayload, rtiSessionUUID = rtiSessionUUID, stats = stats, Budget = Budget, probeLimit = probeLimit })
end
