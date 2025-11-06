# In main.jl

using Distributed, Random, Dates, FLoops, ThreadPinning

# 1. Add worker processes
if nworkers() == 0
    addprocs(max(1, Sys.CPU_THREADS ÷ 2); exeflags="--threads=$(Threads.nthreads()) -O3")
end

# 2. Load modules on ALL processes
#    This makes `InstanceLoader` and `NurseRosterGA` available everywhere
@everywhere begin
    include("InstanceLoader.jl")
    using .InstanceLoader
    include("NurseRosterGA.jl")
    using .NurseRosterGA
end

# 3. Bring modules into scope on the main process (for the script)
using .InstanceLoader
using .NurseRosterGA

# 4. Run the code
const INSTANCE_FILE = joinpath(@__DIR__, "instances", "INRC1_long01.json")
@time best = NurseRosterGA.run(INSTANCE_FILE)