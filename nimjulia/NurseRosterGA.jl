module NurseRosterGA

using Distributed, Random, Dates, FLoops, ThreadPinning
using ..InstanceLoader   # relative import – file must be in same folder
export run

# -----------------------------------------------------------
#  GA parameters
# -----------------------------------------------------------
const POP      = 800
const GENS     = 500
const PATIENCE = 50
const OFF      = UInt8(0)          # still used as a convenience constant

# -----------------------------------------------------------
#  individual representation  (BINARY ENCODING)
# -----------------------------------------------------------
struct Individual
    genes::BitArray{3}          # (nurses × days × shifts)
    hard_pen::Int
    soft_pen::Int
end

# -----------------------------------------------------------
#  helpers for binary -> UInt8 and vice-versa
# -----------------------------------------------------------
"Return the shift assigned to nurse n on day d (OFF if none)"
function get_shift(genes::BitArray{3}, n, d)
    for s in 1:size(genes,3)
        genes[n,d,s] && return UInt8(s)
    end
    return OFF
end

"Set nurse n, day d to shift s (turn every other bit off for that n,d)"
function set_shift!(genes::BitArray{3}, n, d, s::UInt8)
    for sh in 1:size(genes,3)
        genes[n,d,sh] = false
    end
    if s != OFF
        genes[n,d,s] = true
    end
    genes
end

# -----------------------------------------------------------
#  genetic operators  (rewritten for binary)
# -----------------------------------------------------------
function constructive_seed!(genes::BitArray{3}, rng)
    fill!(genes, false)
    for d in 1:_INSTANCE.num_days, s in 1:_INSTANCE.num_shifts, k in 1:_INSTANCE.num_skills
        need = _INSTANCE.demand[d, s, k]
        need == 0 && continue
        pool = _ALLOWED_CACHE[d, s, k]
        shuffle!(rng, pool)
        assigned = 0
        for n in pool
            get_shift(genes, n, d) == OFF || continue        # already assigned
            set_shift!(genes, n, d, UInt8(s))
            assigned += 1
            assigned == need && break
        end
    end
end

function crossover(p1::BitArray{3}, p2::BitArray{3}, rng)
    cut = rand(rng, 1:(_INSTANCE.num_days-1))
    c1 = similar(p1); c2 = similar(p2)
    c1[:, 1:cut, :]     .= p1[:, 1:cut, :]
    c1[:, cut+1:end, :] .= p2[:, cut+1:end, :]
    c2[:, 1:cut, :]     .= p2[:, 1:cut, :]
    c2[:, cut+1:end, :] .= p1[:, cut+1:end, :]
    c1, c2
end

function mutate!(genes::BitArray{3}, rng; rate=0.03)
    for n in 1:_INSTANCE.num_nurses
        rand(rng) > rate && continue
        d1, d2 = rand(rng, 1:_INSTANCE.num_days, 2)
        s1 = get_shift(genes, n, d1)
        s2 = get_shift(genes, n, d2)
        set_shift!(genes, n, d1, s2)
        set_shift!(genes, n, d2, s1)
    end
end

function repair!(genes::BitArray{3})
    for d in 1:_INSTANCE.num_days, s in 1:_INSTANCE.num_shifts
        need = Int(_INSTANCE.total_demand_per_shift[d, s])
        have = count(genes[:, d, s])
        Δ = need - have
        Δ == 0 && continue
        if Δ > 0
            for n in 1:_INSTANCE.num_nurses
                get_shift(genes, n, d) == OFF || continue
                _INSTANCE.nurses[n].unav[d] && continue
                set_shift!(genes, n, d, UInt8(s))
                Δ -= 1
                Δ == 0 && break
            end
        else
            for n in 1:_INSTANCE.num_nurses
                get_shift(genes, n, d) == UInt8(s) || continue
                set_shift!(genes, n, d, OFF)
                Δ += 1
                Δ == 0 && break
            end
        end
    end
end

# -----------------------------------------------------------
#  evaluation  (only the helpers that touch genes changed)
# -----------------------------------------------------------
function calc_hard(genes::BitArray{3})
    pen = 0
    for n in 1:_INSTANCE.num_nurses
        last = OFF
        for d in 1:_INSTANCE.num_days
            s = get_shift(genes, n, d)
            if _INSTANCE.forbidden_successions[last+1, s+1]; pen += 1_000_000; end
            last = s
        end
    end
    for d in 1:_INSTANCE.num_days, s in 1:_INSTANCE.num_shifts, k in 1:_INSTANCE.num_skills
        need = _INSTANCE.demand[d, s, k]
        need == 0 && continue
        cov = 0
        for n in 1:_INSTANCE.num_nurses
            get_shift(genes, n, d) == UInt8(s) && _INSTANCE.nurses[n].skills[k] && (cov += 1)
        end
        pen += max(0, need - cov) * 1_000_000
    end
    pen
end

function calc_soft(genes::BitArray{3})
    pen = 0
    for d in 1:_INSTANCE.num_days, s in 1:_INSTANCE.num_shifts, k in 1:_INSTANCE.num_skills
        opt = _INSTANCE.optimal_demand[d, s, k]
        cov = 0
        for n in 1:_INSTANCE.num_nurses
            get_shift(genes, n, d) == UInt8(s) && _INSTANCE.nurses[n].skills[k] && (cov += 1)
        end
        pen += abs(opt - cov) * 30
    end
    for n in 1:_INSTANCE.num_nurses
        nr = _INSTANCE.nurses[n]; ct = nr.contract
        total_work = 0; tot_weekends = 0
        cons_work  = 0; cons_off = 0
        cons_shift = zeros(Int, _INSTANCE.num_shifts)
        last = OFF
        for d in 1:_INSTANCE.num_days
            s = get_shift(genes, n, d)
            for p in nr.preferences
                p.day == d || continue
                if (p.shift_id == OFF && s != OFF) || (p.shift_id != OFF && s != p.shift_id); pen += p.weight; end
            end
            if s != OFF
                total_work += 1; cons_work += 1; cons_off = 0
                cons_work > ct.max_consecutive_work && (pen += 30)
            else
                cons_work > 0 && cons_work < ct.min_consecutive_work && (pen += 30)
                cons_work = 0; cons_off += 1
                cons_off > ct.max_consecutive_off && (pen += 30)
            end
            for sid in 1:_INSTANCE.num_shifts
                st = _INSTANCE.shift_types[sid]
                if s == UInt8(sid)
                    cons_shift[sid] += 1
                    cons_shift[sid] > st.max_consecutive && (pen += 15)
                elseif last == UInt8(sid)
                    cons_shift[sid] < st.min_consecutive && (pen += 15)
                    cons_shift[sid] = 0
                end
            end
            day_of_week = (d - 1) % 7 + 1
            if day_of_week == 6
                sun_s = d < _INSTANCE.num_days ? get_shift(genes, n, d+1) : OFF
                sat_on = s != OFF; sun_on = sun_s != OFF
                (sat_on || sun_on) && (tot_weekends += 1)
                ct.needs_complete_weekends && (sat_on ⊻ sun_on) && (pen += 30)
            end
            last = s
        end
        cons_work > 0 && cons_work < ct.min_consecutive_work && (pen += 30)
        cons_off > 0 && cons_off < ct.min_consecutive_off && (pen += 30)
        for sid in 1:_INSTANCE.num_shifts
            cs = cons_shift[sid]
            cs > 0 && cs < _INSTANCE.shift_types[sid].min_consecutive && (pen += 15)
        end
        pen += max(0, total_work - ct.max_total_work) * 20
        pen += max(0, ct.min_total_work - total_work) * 20
        pen += max(0, tot_weekends - ct.max_weekends) * 30
    end
    pen
end

evaluate(genes::BitArray{3}) = Individual(copy(genes), calc_hard(genes),
                                          calc_hard(genes) > 0 ? 0 : calc_soft(genes))

# -----------------------------------------------------------
#  worker routines  (only the chromosome type changed)
# -----------------------------------------------------------
function worker_init(subsize)
    rng = TaskLocalRNG()
    pop = Vector{Individual}(undef, subsize)
    for i in 1:subsize
        chrom = BitArray{3}(undef, _INSTANCE.num_nurses, _INSTANCE.num_days, _INSTANCE.num_shifts)
        constructive_seed!(chrom, rng)
        pop[i] = evaluate(chrom)
    end
    sort!(pop, by = x -> (x.hard_pen, x.soft_pen))
    pop
end

function worker_step!(pop)
    sort!(pop, by = x -> (x.hard_pen, x.soft_pen))
    newpop = Vector{Individual}(undef, length(pop))
    rng  = TaskLocalRNG()
    newpop[1] = Individual(copy(pop[1].genes), pop[1].hard_pen, pop[1].soft_pen)
    @floop ThreadedEx() for i in 2:length(pop)
        rng_i = TaskLocalRNG()
        p1 = pop[rand(rng_i, 1:min(50, length(pop)))]
        p2 = pop[rand(rng_i, 1:min(50, length(pop)))]
        p1 === p2 && (p2 = pop[rand(rng_i, 1:min(50, length(pop)))])
        c, _ = crossover(p1.genes, p2.genes, rng_i)
        mutate!(c, rng_i)
        repair!(c)
        newpop[i] = evaluate(c)
    end
    empty!(pop)
    append!(pop, newpop)
    sort!(pop, by = x -> (x.hard_pen, x.soft_pen))
    pop[1]
end

# ------------------------------------------------------------------
#  driver –  unchanged
# ------------------------------------------------------------------
function run(instance_path)
    println("Loading instance $instance_path")
    inst = InstanceLoader.load_instance(instance_path)
    alc  = InstanceLoader.precompute_allowed(inst)

    function _set_worker_globals(I, A)
        @eval(Main.NurseRosterGA, _INSTANCE      = $I)
        @eval(Main.NurseRosterGA, _ALLOWED_CACHE = $A)
        nothing
    end

    @sync for p in workers()
        @async remotecall_wait(_set_worker_globals, p, inst, alc)
    end

    wids = workers()
    nw   = length(wids)
    subs = let base = POP ÷ nw, rem = POP % nw
        [base + (i ≤ rem ? 1 : 0) for i in 1:nw]
    end

    println("Initialising $POP individuals")
    @sync for (i, pid) in enumerate(wids)
        @async remotecall_fetch(pid, subs[i]) do s
            global _local_pop = NurseRosterGA.worker_init(s)
            nothing
        end
    end

    best_hist = Tuple{Int, Int}[]
    all_best  = fetch.([@spawnat pid _local_pop[1] for pid in wids])
    sort!(all_best, by = x -> (x.hard_pen, x.soft_pen))
    best_ever = all_best[1]
    push!(best_hist, (best_ever.hard_pen, best_ever.soft_pen))
    println("Gen 0  best=(H:$(best_ever.hard_pen), S:$(best_ever.soft_pen))  $(now())")

    for g in 1:GENS
        best_inds = fetch.([@spawnat pid NurseRosterGA.worker_step!(_local_pop) for pid in wids])
        cur_best  = first(sort(best_inds, by = x -> (x.hard_pen, x.soft_pen)))
        push!(best_hist, (cur_best.hard_pen, cur_best.soft_pen))
        if cur_best.hard_pen < best_ever.hard_pen ||
           (cur_best.hard_pen == best_ever.hard_pen && cur_best.soft_pen < best_ever.soft_pen)
            best_ever = cur_best
        end
        g % 10 == 0 && println("Gen $g  best=(H:$(best_ever.hard_pen), S:$(best_ever.soft_pen))  $(now())")
        if length(best_hist) > PATIENCE &&
           all(==(best_hist[end]), best_hist[end-PATIENCE+1:end])
            println("Early stop at gen $g (no improvement $PATIENCE gens)")
            break
        end
    end
    println("="^50)
    println("Final best  (H:$(best_ever.hard_pen), S:$(best_ever.soft_pen))")
    println("="^50)
    best_ever
end

end  # module NurseRosterGA