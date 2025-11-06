module InstanceLoader

using JSON, Dates
export INRCInstance, load_instance, precompute_allowed

struct INRCShiftType; id::UInt8; min_consecutive::Int; max_consecutive::Int; end
struct INRCContract; min_total_work::Int; max_total_work::Int; min_consecutive_work::Int; max_consecutive_work::Int; min_consecutive_off::Int; max_consecutive_off::Int; max_weekends::Int; needs_complete_weekends::Bool; end
struct INRCPreference; day::Int; shift_id::UInt8; weight::Int; end
struct INRCNurse; id::Int; skills::BitVector; contract::INRCContract; unav::BitVector; preferences::Vector{INRCPreference}; end
struct INRCInstance
    num_days::Int; num_nurses::Int; num_shifts::Int; num_skills::Int
    shift_map::Dict{String,UInt8}; skill_map::Dict{String,Int}
    shift_types::Vector{INRCShiftType}; nurses::Vector{INRCNurse}
    demand::Array{UInt8,3}; optimal_demand::Array{UInt8,3}; total_demand_per_shift::Matrix{UInt8}; forbidden_successions::Matrix{Bool}
end

function INRCInstance(dict::Dict{String,Any})
    # --- Basic Instance Data ---
    num_days   = dict["period"]["horizon"]
    num_skills = length(dict["instanceDefinitions"]["skillTypeIds"])
    num_shifts = length(dict["instanceDefinitions"]["shiftTypes"])
    num_nurses = length(dict["employees"])

    # --- Skill Map ---
    skill_map = Dict{String,Int}()
    for (i,sk_name) in enumerate(dict["instanceDefinitions"]["skillTypeIds"])
        skill_map[sk_name] = i
    end

    # --- Shift Map & Shift Types ---
    shift_map  = Dict("OFF"=>UInt8(0))
    for (i,s) in enumerate(dict["instanceDefinitions"]["shiftTypes"])
        shift_map[s["id"]] = UInt8(i)
    end
    
    shift_types = Vector{INRCShiftType}(undef, num_shifts)
    forbidden   = falses(num_shifts+1, num_shifts+1)

    for s_dict in dict["instanceDefinitions"]["shiftTypes"]
        s_id = shift_map[s_dict["id"]]
        
        # NOTE: min/max consecutive per shift is NOT in this JSON format.
        # Using 0 and num_days as safe defaults.
        shift_types[s_id] = INRCShiftType(s_id, 0, num_days) 
        
        # Map "canNotPrecede" to "forbiddenSuccessions"
        if haskey(s_dict, "canNotPrecede")
            from_shift_id = shift_map[s_dict["id"]]
            for to_shift_str in s_dict["canNotPrecede"]
                to_shift_id = shift_map[to_shift_str]
                forbidden[from_shift_id + 1, to_shift_id + 1] = true
            end
        end
    end

    # --- Contracts ---
    # NOTE: This is a major adaptation. "contracts" -> "constraintSets"
    contracts = Dict{String,INRCContract}()
    for c in dict["instanceDefinitions"]["constraintSets"]
        # Find the relevant constraint parts
        counter_constr = first(filter(x -> x["variant"] == "daysWorked", c["counterConstraints"]))
        series_work = first(filter(x -> x["variant"] == "daysWorked", c["seriesConstraints"]))
        series_off = first(filter(x -> x["variant"] == "daysIdle", c["seriesConstraints"]))

        min_total = counter_constr["min"]
        max_total = counter_constr["max"]
        min_consec_w = series_work["min"]
        max_consec_w = series_work["max"]
        min_consec_o = series_off["min"]
        max_consec_o = series_off["max"]
        
        # NOTE: maxWeekends is not in this JSON. Using num_weeks as default.
        max_wk = ceil(Int, num_days / 7) 
        
        needs_cw = haskey(c, "completeWeekends")

        contracts[c["id"]] = INRCContract(min_total, max_total, min_consec_w, max_consec_w,
                                          min_consec_o, max_consec_o, max_wk, needs_cw)
    end

    # --- Nurses ---
    nurses = Vector{INRCNurse}(undef, num_nurses)
    for (i,n_dict) in enumerate(dict["employees"])
        
        # Get nurse skills
        skills = falses(num_skills)
        for sk in n_dict["skillTypes"]
            skills[skill_map[sk["skillTypeId"]]] = true
        end

        # Get unavailabilities
        unav = falses(num_days)
        if haskey(n_dict, "requests") && haskey(n_dict["requests"], "timeOffRequests")
            for u in n_dict["requests"]["timeOffRequests"]
                unav[u["dayIndex"]+1] = true # 0-indexed to 1-indexed
            end
        end

        # Get preferences (from "shiftOffRequests")
        prefs = INRCPreference[]
        if haskey(n_dict, "requests") && haskey(n_dict["requests"], "shiftOffRequests")
            for p in n_dict["requests"]["shiftOffRequests"]
                day = p["dayIndex"] + 1
                shift_id = shift_map[p["shiftTypeId"]]
                # Use the "Soft" value as the weight
                weight = haskey(p["constraintType"], "Soft") ? p["constraintType"]["Soft"] : 0
                if weight > 0
                    push!(prefs, INRCPreference(day, shift_id, weight))
                end
            end
        end
        
        contract_id = n_dict["constraintSetId"]
        nurses[i] = INRCNurse(i, skills, contracts[contract_id], unav, prefs)
    end

    # --- Demand ---
    demand     = zeros(UInt8, num_days, num_shifts, num_skills)
    opt_demand = zeros(UInt8, num_days, num_shifts, num_skills)
    
    if haskey(dict, "coverageRequirements")
        for r in dict["coverageRequirements"]
            d  = r["dayIndex"]+1
            sk = skill_map[r["skillTypeId"]]
            
            # NOTE: This JSON has min/max, not min/optimal.
            # Mapping hard "demand" to min and soft "optimal_demand" to max.
            min_val = r["min"]
            opt_val = r["max"] # Using max as optimal

            for shift_str in r["shiftTypeIds"]
                s = shift_map[shift_str]
                demand[d,s,sk]     = min_val
                opt_demand[d,s,sk] = opt_val
            end
        end
    end

    # --- Finalize ---
    total = dropdims(sum(demand, dims=3), dims=3)
    INRCInstance(num_days, num_nurses, num_shifts, num_skills,
                 shift_map, skill_map, shift_types, nurses,
                 demand, opt_demand, Matrix{UInt8}(total), forbidden)
end
load_instance(path) = INRCInstance(JSON.parsefile(path))

function precompute_allowed(inst)
    allowed = Array{Vector{Int}}(undef, inst.num_days, inst.num_shifts, inst.num_skills)
    for d in 1:inst.num_days, s in 1:inst.num_shifts, k in 1:inst.num_skills
        list = Int[]
        for n in 1:inst.num_nurses
            nr = inst.nurses[n]
            if !nr.unav[d] && nr.skills[k]; push!(list, n); end
        end
        allowed[d,s,k] = list
    end
    allowed
end

end  # module InstanceLoader