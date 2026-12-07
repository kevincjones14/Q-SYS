local f, e = loadfile(arg[1]); print(f and "syntax ok" or e); os.exit(f and 0 or 1)
