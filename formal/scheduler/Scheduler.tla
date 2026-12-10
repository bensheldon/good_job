----------------------------- MODULE Scheduler -----------------------------
(* A specification of how we expect GoodJob to work: a process starts
   schedulers while other threads read every scheduler's stats, as
   Process.process_state does for the heartbeat. Written in PlusCal.
   README.md maps each step to its Ruby method. Its invariants and
   properties are at the top of the algorithm, in the define block. *)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Schedulers,  \* the schedulers that are started
  Readers,     \* the threads that read every scheduler's stats
  Mutant       \* "none", or a deliberate break that some property must catch

(* --algorithm Scheduler

variables
  \* each scheduler: it has its thread pool (@executor), and it is in
  \* Scheduler.instances, where other threads can find it
  ready = [s \in Schedulers |-> FALSE],
  visible = [s \in Schedulers |-> FALSE],
  \* a reader called a method on a scheduler that was not ready
  crashed = FALSE,
  reads = 0;

define
  \* ==========================================================================
  \* INVARIANTS AND PROPERTIES. They state the properties in README.md, "scheduler".
  \* Each must hold in every order of the steps below, in every model.
  \* ==========================================================================

  \* A scheduler that other threads can find is ready to be used.
  VisibleIsReady == \A s \in Schedulers : visible[s] => ready[s]

  \* No thread fails because it used a scheduler that was not ready.
  NoCrash == ~crashed

  \* The type invariant: every variable holds the kind of value that it should.
  \* This is not from README.md. It is the customary first check of a TLA+
  \* specification, and it catches mistakes in the specification itself.
  TypeOK ==
    /\ ready \in [Schedulers -> BOOLEAN]
    /\ visible \in [Schedulers -> BOOLEAN]
    /\ crashed \in BOOLEAN
    /\ reads \in Nat
end define;

\* Scheduler#initialize, and create_executor in it. The thread pool is made
\* first, and then the scheduler adds itself to Scheduler.instances.
fair process scheduler \in Schedulers
begin
First:
  if Mutant = "register_first" then
    visible[self] := TRUE;
  else
    ready[self] := TRUE;
  end if;
Second:
  ready[self] := TRUE;
  visible[self] := TRUE;
end process;

\* Another thread reads the stats of every scheduler: Process.process_state,
\* which a job thread calls when it registers the process.
fair process reader \in Readers
variable found = {};
begin
List:
  \* Scheduler.instances
  found := {s \in Schedulers : visible[s]};
Read:
  \* Scheduler#stats on each, which calls a method on the thread pool
  while found # {} do
    with s \in found do
      crashed := crashed \/ ~ready[s];
      reads := reads + 1;
      found := found \ {s};
    end with;
  end while;
end process;

end algorithm; *)
\* BEGIN TRANSLATION (chksum(pcal) = "5ce9ab47" /\ chksum(tla) = "3242a8fa")
VARIABLES ready, visible, crashed, reads, pc

(* define statement *)
VisibleIsReady == \A s \in Schedulers : visible[s] => ready[s]


NoCrash == ~crashed




TypeOK ==
  /\ ready \in [Schedulers -> BOOLEAN]
  /\ visible \in [Schedulers -> BOOLEAN]
  /\ crashed \in BOOLEAN
  /\ reads \in Nat

VARIABLE found

vars == << ready, visible, crashed, reads, pc, found >>

ProcSet == (Schedulers) \cup (Readers)

Init == (* Global variables *)
        /\ ready = [s \in Schedulers |-> FALSE]
        /\ visible = [s \in Schedulers |-> FALSE]
        /\ crashed = FALSE
        /\ reads = 0
        (* Process reader *)
        /\ found = [self \in Readers |-> {}]
        /\ pc = [self \in ProcSet |-> CASE self \in Schedulers -> "First"
                                        [] self \in Readers -> "List"]

First(self) == /\ pc[self] = "First"
               /\ IF Mutant = "register_first"
                     THEN /\ visible' = [visible EXCEPT ![self] = TRUE]
                          /\ ready' = ready
                     ELSE /\ ready' = [ready EXCEPT ![self] = TRUE]
                          /\ UNCHANGED visible
               /\ pc' = [pc EXCEPT ![self] = "Second"]
               /\ UNCHANGED << crashed, reads, found >>

Second(self) == /\ pc[self] = "Second"
                /\ ready' = [ready EXCEPT ![self] = TRUE]
                /\ visible' = [visible EXCEPT ![self] = TRUE]
                /\ pc' = [pc EXCEPT ![self] = "Done"]
                /\ UNCHANGED << crashed, reads, found >>

scheduler(self) == First(self) \/ Second(self)

List(self) == /\ pc[self] = "List"
              /\ found' = [found EXCEPT ![self] = {s \in Schedulers : visible[s]}]
              /\ pc' = [pc EXCEPT ![self] = "Read"]
              /\ UNCHANGED << ready, visible, crashed, reads >>

Read(self) == /\ pc[self] = "Read"
              /\ IF found[self] # {}
                    THEN /\ \E s \in found[self]:
                              /\ crashed' = (crashed \/ ~ready[s])
                              /\ reads' = reads + 1
                              /\ found' = [found EXCEPT ![self] = found[self] \ {s}]
                         /\ pc' = [pc EXCEPT ![self] = "Read"]
                    ELSE /\ pc' = [pc EXCEPT ![self] = "Done"]
                         /\ UNCHANGED << crashed, reads, found >>
              /\ UNCHANGED << ready, visible >>

reader(self) == List(self) \/ Read(self)

(* Allow infinite stuttering to prevent deadlock on termination. *)
Terminating == /\ \A self \in ProcSet: pc[self] = "Done"
               /\ UNCHANGED vars

Next == (\E self \in Schedulers: scheduler(self))
           \/ (\E self \in Readers: reader(self))
           \/ Terminating

Spec == /\ Init /\ [][Next]_vars
        /\ \A self \in Schedulers : WF_vars(scheduler(self))
        /\ \A self \in Readers : WF_vars(reader(self))

Termination == <>(\A self \in ProcSet: pc[self] = "Done")

\* END TRANSLATION 

FairSpec == Spec

\* --- states that must be reachable, each stated as its denial ---

NeverRead       == reads = 0
NeverAllVisible == \E s \in Schedulers : ~visible[s]
=============================================================================
