--------------------------- MODULE Manifest ---------------------------
EXTENDS Naturals
CONSTANT MatchContents
VARIABLES file, indexed, pending, flight, settled, interruptions
vars == <<file, indexed, pending, flight, settled, interruptions>>

Init == /\ file = 1 /\ indexed = 1 /\ pending = TRUE
        /\ flight = 0 /\ settled = 0 /\ interruptions = 0

TypeOK == /\ file \in 1..2 /\ indexed \in 1..file
          /\ pending \in BOOLEAN /\ flight \in 0..file
          /\ settled \in 0..file /\ interruptions \in 0..1

Start == /\ pending /\ flight = 0 /\ indexed = file
         /\ flight' = indexed
         /\ UNCHANGED <<file, indexed, pending, settled, interruptions>>

Refresh == /\ pending /\ file = 1
           /\ file' = 2
           /\ UNCHANGED <<indexed, pending, flight, settled, interruptions>>

CommitOrRecover == /\ indexed # file
                   /\ indexed' = file
                   /\ UNCHANGED <<file, pending, flight, settled, interruptions>>

Interrupt == /\ interruptions = 0 /\ (flight # 0 \/ indexed # file)
             /\ interruptions' = 1 /\ flight' = 0
             /\ UNCHANGED <<file, indexed, pending, settled>>

Complete == /\ flight # 0 /\ indexed = file
            /\ flight' = 0
            /\ IF MatchContents /\ flight # indexed
                  THEN UNCHANGED <<pending, settled>>
                  ELSE /\ pending' = FALSE /\ settled' = flight
            /\ UNCHANGED <<file, indexed, interruptions>>

Next == Start \/ Refresh \/ CommitOrRecover \/ Interrupt \/ Complete
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
OnlyCurrentResult == ~pending => settled = file
EventuallySettled == <> (~pending)
=======================================================================
