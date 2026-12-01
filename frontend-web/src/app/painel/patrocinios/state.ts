import type { DecisionAction } from "./validation";

export type DecisionFieldError = {
  field: "valid_from" | "valid_to" | "reason";
  message: string;
};

export type DecisionActionState = {
  status: "idle" | "done" | "error";
  message: string | null;
  fieldError: DecisionFieldError | null;
  reload: boolean;
  doneAction: DecisionAction | null;
  storeName: string;
  attempt: number;
};

export const DECISION_INITIAL_STATE: DecisionActionState = {
  status: "idle",
  message: null,
  fieldError: null,
  reload: false,
  doneAction: null,
  storeName: "",
  attempt: 0,
};
