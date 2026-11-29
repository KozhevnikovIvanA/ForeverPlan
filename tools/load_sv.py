import json, sys
from lupa import LuaRuntime
def lua_to_py(o):
    if hasattr(o, 'items') and type(o).__name__ == '_LuaTable':
        d = {}
        for k, v in o.items():
            d[k] = lua_to_py(v)
        keys = list(d.keys())
        if keys and all(isinstance(k, int) for k in keys) and sorted(keys) == list(range(1, len(keys)+1)):
            return [d[i] for i in range(1, len(keys)+1)]
        return d
    return o
L = LuaRuntime(register_eval=False)
src = open(sys.argv[1], encoding='utf-8', errors='replace').read()
env = L.eval('function(src) local env = {} local f, e = load(src, "sv", "t", env) if not f then error(e) end f() return env end')(src)
data = lua_to_py(env)
json.dump(data, open(sys.argv[2], 'w'), default=str)
